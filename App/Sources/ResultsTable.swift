import SwiftUI
import AppKit
import Quartz
import IndexCore
import UniformTypeIdentifiers

struct ResultsTable: NSViewRepresentable {
    var rows: [FileRecord]
    var onSort: (QueryEngine.SortKey, Bool) -> Void
    var onSelect: (FileRecord?) -> Void
    var onActivate: (FileRecord) -> Void

    var onLoadMore: (UInt64) -> Void
    var onRename: (FileRecord) -> Void
    var onError: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = ResultList()
        table.actions = context.coordinator
        for (key, title, width) in [("name","Name",260),("path","Path",380),("size","Size",90),("kind","Kind",130),("mtime","Date Modified",160)] {
            let col = NSTableColumn(identifier: .init(key))
            col.title = title; col.width = CGFloat(width)
            col.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: true)
            table.addTableColumn(col)
        }
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.usesAlternatingRowBackgroundColors = true

        // Right-click context menu — items target the coordinator; coordinator
        // resolves the clicked row at action time via table.clickedRow. The
        // "Open With" submenu is per-file, so it's rebuilt lazily by the coordinator
        // (its menu delegate) when the user hovers it — see menuNeedsUpdate.
        let menu = NSMenu()
        func add(_ title: String, _ sel: Selector) {
            let mi = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            mi.target = context.coordinator
            menu.addItem(mi)
        }
        add("Open", #selector(Coordinator.ctxOpen))
        let openWith = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
        let openWithSub = NSMenu(title: "Open With")
        openWithSub.delegate = context.coordinator
        openWith.submenu = openWithSub
        menu.addItem(openWith)
        context.coordinator.openWithMenu = openWithSub
        menu.addItem(.separator())
        add("Reveal in Finder", #selector(Coordinator.ctxReveal))
        add("Copy Path", #selector(Coordinator.ctxCopyPath))
        add("Copy Name", #selector(Coordinator.ctxCopyName))
        menu.addItem(.separator())
        add("Move to Trash", #selector(Coordinator.ctxTrash))
        table.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        context.coordinator.table = table
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.update(self)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
        var parent: ResultsTable
        weak var table: ResultList?
        weak var openWithMenu: NSMenu?
        private var deferredUpdate: ResultsTable?
        private var editing: FileRecord?
        private var renamedSelection: FileRecord?
        var suppressSelectionCallback = false
        init(_ p: ResultsTable) { parent = p }

        var selected: FileRecord? {
            guard let table, parent.rows.indices.contains(table.selectedRow) else { return nil }
            let row = parent.rows[table.selectedRow]
            if let renamedSelection, renamedSelection.id == row.id { return renamedSelection }
            return row
        }

        func update(_ value: ResultsTable) {
            guard editing == nil else { deferredUpdate = value; return }
            let old = parent.rows
            let id = selected?.id
            parent = value
            guard old != value.rows, let table else { return }
            if value.rows.count > old.count && value.rows.starts(with: old) {
                table.insertRows(at: IndexSet(integersIn: old.count..<value.rows.count), withAnimation: [])
                return
            }
            suppressSelectionCallback = true
            table.reloadData()
            if let id {
                var row = parent.rows.firstIndex(where: { $0.id == id })
                if row == nil, let renamedSelection, renamedSelection.id == id {
                    row = parent.rows.firstIndex(where: { $0.path == renamedSelection.path })
                    self.renamedSelection = nil
                }
                if let row { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
            }
            suppressSelectionCallback = false
            if selected?.id != id {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.parent.onSelect(self.selected)
                }
            }
            table.refreshPreview()
        }

        func beginRename() {
            guard let table, let record = selected, record.path != "/", editing == nil else { return }
            let column = table.column(withIdentifier: .init("name"))
            guard column >= 0, let cell = table.view(atColumn: column, row: table.selectedRow, makeIfNecessary: true) as? NSTableCellView,
                  let field = cell.textField else { return }
            editing = record
            field.delegate = self
            field.isEditable = true
            field.selectText(nil)
            let stem = record.isDir ? record.name : (record.name as NSString).deletingPathExtension
            field.currentEditor()?.selectedRange = NSRange(location: 0, length: (stem as NSString).length)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard editing != nil, let field = control as? NSTextField else { return false }
            let commit = command == #selector(NSResponder.insertNewline(_:))
            guard commit || command == #selector(NSResponder.cancelOperation(_:)) else { return false }
            finishRename(field, proposed: commit ? textView.string : nil, restoreFocus: true)
            return true
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            finishRename(field, proposed: nil, restoreFocus: false)
        }

        private func finishRename(_ field: NSTextField, proposed: String?, restoreFocus: Bool) {
            guard let record = editing else { return }
            editing = nil
            field.delegate = nil
            if restoreFocus { table?.window?.makeFirstResponder(table) }
            field.isEditable = false
            field.isSelectable = false
            field.stringValue = record.name
            if let proposed {
                do {
                    try ResultActions.rename(record, to: proposed)
                    field.stringValue = proposed
                    let renamed = record.renamed(to: proposed)
                    renamedSelection = renamed
                    parent.onRename(renamed)
                } catch { parent.onError(error.localizedDescription) }
            }
            if let value = deferredUpdate {
                deferredUpdate = nil
                update(value)
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.rows.count }

        // Report the user's row pick up to the model so the menu bar can act on it.
        // Skipped during programmatic reselection (see updateNSView).
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !suppressSelectionCallback, let t = table else { return }
            let r = t.selectedRow
            if r < 0 || !parent.rows.indices.contains(r) || parent.rows[r].id != renamedSelection?.id {
                renamedSelection = nil
            }
            t.refreshPreview()
            parent.onSelect(selected)
        }

        func tableView(_ t: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
            let rec = parent.rows[row]
            let key = col?.identifier.rawValue
            // Name column carries the file-type icon; everything else is text-only.
            if key == "name" {
                if row >= parent.rows.count - 12 {
                    Task { @MainActor [weak self] in self?.parent.onLoadMore(rec.id) }
                }
                let cell = nameCell(t)
                cell.textField?.stringValue = rec.name
                cell.imageView?.image = FileIcons.icon(ext: Self.ext(rec.name), isDir: rec.isDir)
                return cell
            }
            let cell = textCell(t)
            cell.textField?.lineBreakMode = .byTruncatingTail
            cell.textField?.textColor = .labelColor
            cell.toolTip = nil
            switch key {
            case "path":
                let folder = (rec.path as NSString).deletingLastPathComponent
                cell.textField?.stringValue = folder
                cell.textField?.lineBreakMode = .byTruncatingMiddle
                cell.textField?.textColor = .secondaryLabelColor
                cell.toolTip = folder
            case "size": cell.textField?.stringValue = rec.isDir ? "--" : ByteCountFormatter.string(fromByteCount: Int64(rec.size), countStyle: .file)
            case "kind": cell.textField?.stringValue = FileIcons.kind(ext: Self.ext(rec.name), isDir: rec.isDir)
            case "mtime": cell.textField?.stringValue = Self.df.string(from: Date(timeIntervalSince1970: TimeInterval(rec.mtime)))
            default: break
            }
            return cell
        }

        private static func ext(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }

        // Text-only reusable cell (path / size / kind / date columns).
        @MainActor private func textCell(_ t: NSTableView) -> NSTableCellView {
            let id = NSUserInterfaceItemIdentifier("cell")
            if let c = t.makeView(withIdentifier: id, owner: self) as? NSTableCellView { return c }
            let c = NSTableCellView()
            let tf = NSTextField(labelWithString: "")
            tf.maximumNumberOfLines = 1
            tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            c.textField = tf; c.addSubview(tf)
            tf.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 4),
                tf.trailingAnchor.constraint(lessThanOrEqualTo: c.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: c.centerYAnchor)])
            c.identifier = id
            return c
        }

        // Name cell: 16×16 icon on the left, name text after it.
        @MainActor private func nameCell(_ t: NSTableView) -> NSTableCellView {
            let id = NSUserInterfaceItemIdentifier("namecell")
            if let c = t.makeView(withIdentifier: id, owner: self) as? NSTableCellView { return c }
            let c = NSTableCellView()
            let iv = NSImageView()
            iv.imageScaling = .scaleProportionallyUpOrDown
            let tf = NSTextField(labelWithString: "")
            c.imageView = iv; c.textField = tf
            c.addSubview(iv); c.addSubview(tf)
            iv.translatesAutoresizingMaskIntoConstraints = false
            tf.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 4),
                iv.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 16),
                iv.heightAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 4),
                tf.trailingAnchor.constraint(lessThanOrEqualTo: c.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: c.centerYAnchor)])
            c.identifier = id
            return c
        }

        func tableView(_ t: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
            guard let d = t.sortDescriptors.first, let k = d.key else { return }
            let key: QueryEngine.SortKey = ["name":.name,"path":.path,"size":.size,"kind":.kind,"mtime":.mtime][k] ?? .name
            parent.onSort(key, d.ascending)
        }

        @objc func doubleClicked(_ sender: NSTableView) {
            let r = sender.clickedRow
            if r >= 0 && r < parent.rows.count { parent.onActivate(parent.rows[r]) }
        }

        // Context-menu handlers — resolve the right-clicked row, then delegate to ResultActions.
        private func clickedRecord() -> FileRecord? {
            guard let r = table?.clickedRow, r >= 0, r < parent.rows.count else { return nil }
            return parent.rows[r]
        }
        @objc func ctxOpen()     { if let r = clickedRecord() { ResultActions.open(r) } }
        @objc func ctxReveal()   { if let r = clickedRecord() { ResultActions.reveal(r) } }
        @objc func ctxCopyPath() { if let r = clickedRecord() { ResultActions.copyPath(r) } }
        @objc func ctxCopyName() { if let r = clickedRecord() { ResultActions.copyName(r) } }
        @objc func ctxTrash()    { if let r = clickedRecord() { ResultActions.trash(r) } }

        // Notepad Studio is always pinned in the submenu so any file — even one with
        // no associated app — can be opened with it. Resolved by bundle id at runtime
        // so it works wherever the app is installed (nil if not installed).
        private static let pinnedAppBundleID = "io.alesloas.notepad-studio"

        // Rebuild the "Open With" submenu for the right-clicked file just before it
        // shows: every app LaunchServices can open it with (icon + name, default
        // marked), then the pinned editor, then a "Choose Application…" picker — so
        // there's always something to open with. Chosen app rides on representedObject.
        func menuNeedsUpdate(_ menu: NSMenu) {
            guard menu === openWithMenu else { return }
            menu.removeAllItems()
            guard let rec = clickedRecord() else { return }
            let url = URL(fileURLWithPath: rec.path)
            let ws = NSWorkspace.shared
            var apps = ws.urlsForApplications(toOpen: url)
            let defaultApp = ws.urlForApplication(toOpen: url)

            // Pin Notepad Studio if it isn't already in the associated list.
            if let pinned = ws.urlForApplication(withBundleIdentifier: Self.pinnedAppBundleID),
               !apps.contains(where: { $0.standardizedFileURL == pinned.standardizedFileURL }) {
                apps.append(pinned)
            }

            for app in apps {
                var name = FileManager.default.displayName(atPath: app.path)
                if app.standardizedFileURL == defaultApp?.standardizedFileURL { name += " (default)" }
                let item = NSMenuItem(title: name, action: #selector(ctxOpenWith(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = app
                let icon = ws.icon(forFile: app.path)
                icon.size = NSSize(width: 16, height: 16)
                item.image = icon
                menu.addItem(item)
            }

            menu.addItem(.separator())
            let choose = NSMenuItem(title: "Choose Application…", action: #selector(ctxOpenWithChoose), keyEquivalent: "")
            choose.target = self
            menu.addItem(choose)
        }

        @objc func ctxOpenWith(_ sender: NSMenuItem) {
            guard let r = clickedRecord(), let app = sender.representedObject as? URL else { return }
            ResultActions.open(r, with: app)
        }

        // Browse for any app to open the file with (Finder's "Open With ▸ Other…").
        // Capture the record first — runModal blocks, but clickedRow stays valid.
        @objc func ctxOpenWithChoose() {
            guard let r = clickedRecord() else { return }
            let panel = NSOpenPanel()
            panel.title = "Choose Application"
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            panel.allowedContentTypes = [.application]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            if panel.runModal() == .OK, let app = panel.url {
                ResultActions.open(r, with: app)
            }
        }

        static let df: DateFormatter = { let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short; return f }()
    }
}

@MainActor
final class ResultList: NSTableView, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    weak var actions: ResultsTable.Coordinator?
    private weak var preview: QLPreviewPanel?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard actions?.selected != nil else { super.keyDown(with: event); return }
        switch (event.keyCode, modifiers) {
        case (49, []):
            if let panel = preview, panel.isVisible { panel.orderOut(nil) }
            else { QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil) }
        case (36, []), (76, []): actions?.beginRename()
        case (_, .control) where event.charactersIgnoringModifiers?.lowercased() == "c":
            copy(nil)
        default: super.keyDown(with: event)
        }
    }

    @objc func copy(_ sender: Any?) {
        if let record = actions?.selected { ResultActions.copyFile(record) }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            preview = panel
            panel.dataSource = self
            panel.delegate = self
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            panel.delegate = nil
            preview = nil
        }
    }

    func refreshPreview() {
        guard let preview, preview.isVisible else { return }
        if actions?.selected == nil { preview.orderOut(nil) }
        else { preview.reloadData() }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { actions?.selected == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        actions?.selected.map { NSURL(fileURLWithPath: $0.path) }
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        switch event.keyCode {
        case 49: panel.orderOut(nil)
        case 125, 126: super.keyDown(with: event)
        default: return false
        }
        return true
    }
}
