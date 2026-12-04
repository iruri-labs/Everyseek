import AppKit
import IndexCore
import UniformTypeIdentifiers

@MainActor
enum ResultActions {
    static func open(_ rec: FileRecord) { NSWorkspace.shared.open(URL(fileURLWithPath: rec.path)) }
    static func open(_ rec: FileRecord, with appURL: URL) {
        NSWorkspace.shared.open([URL(fileURLWithPath: rec.path)],
                                withApplicationAt: appURL,
                                configuration: NSWorkspace.OpenConfiguration())
    }
    static func reveal(_ rec: FileRecord) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: rec.path)])
    }
    static func copyPath(_ rec: FileRecord) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(rec.path, forType: .string)
    }
    static func copyName(_ rec: FileRecord) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(rec.name, forType: .string)
    }
    static func copyFile(_ rec: FileRecord) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([NSURL(fileURLWithPath: rec.path)])
    }

    static func rename(_ rec: FileRecord, to name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.utf8.contains(0), rec.path != "/" else {
            throw CoreError(message: "Choose a valid file name.")
        }
        let source = URL(fileURLWithPath: rec.path)
        let destination = source.deletingLastPathComponent().appendingPathComponent(name)
        guard !rec.name.utf8.elementsEqual(name.utf8) else { return }
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                          userInfo: [NSFilePathErrorKey: destination.path])
        }
    }

    static func trash(_ rec: FileRecord) {
        try? FileManager.default.trashItem(at: URL(fileURLWithPath: rec.path), resultingItemURL: nil)
    }

    // Write the current result list to a tab-separated file the user picks. TSV (not
    // CSV) because paths rarely contain tabs but routinely contain commas/quotes that
    // would need escaping; sizes are raw bytes so the file stays script-friendly.
    static func exportResults(_ rows: [FileRecord]) {
        let panel = NSSavePanel()
        panel.title = "Export Results"
        panel.nameFieldStringValue = "Everyseek-results.tsv"
        panel.allowedContentTypes = [.tabSeparatedText, .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var out = "Name\tPath\tSize\tKind\tDate Modified\n"
        for r in rows {
            let ext = (r.name as NSString).pathExtension.lowercased()
            let size = r.isDir ? "" : String(r.size)
            let kind = FileIcons.kind(ext: ext, isDir: r.isDir)
            let date = df.string(from: Date(timeIntervalSince1970: TimeInterval(r.mtime)))
            out += "\(r.name)\t\(r.path)\t\(size)\t\(kind)\t\(date)\n"
        }
        try? out.write(to: url, atomically: true, encoding: .utf8)
    }
}
