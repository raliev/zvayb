import Foundation

/// The last N swipes as JSON lines in the App Group container
/// (Library/Bridge/swipes.jsonl): written by the keyboard, exported and
/// cleared by the app. Lines are opaque here; SwipeCore defines their format.
public enum SwipeJournal {
    private static let queue = DispatchQueue(label: "swipe.journal", qos: .utility)
    /// Appends since the last size check (nil: not checked yet in this process).
    /// Trimming rewrites the file, so it runs rarely.
    private static var sinceTrim: Int?

    public static var url: URL? { VoiceBridge.container?.appendingPathComponent("swipes.jsonl") }

    public static func append(_ line: Data, keep: Int) {
        queue.async {
            guard let url else { return }
            var data = line
            data.append(0x0A)
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(data)
                try? h.close()
            } else {
                try? data.write(to: url)
            }
            let n = sinceTrim.map { $0 + 1 } ?? .max
            sinceTrim = n
            // Let the file overshoot by 20% so trimming happens once per keep/5 swipes.
            if n >= max(keep / 5, 1) {
                sinceTrim = 0
                trim(url, keep: keep)
            }
        }
    }

    private static func trim(_ url: URL, keep: Int) {
        guard let data = try? Data(contentsOf: url) else { return }
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        guard lines.count > keep else { return }
        var out = Data()
        for l in lines.suffix(keep) { out.append(l); out.append(0x0A) }
        try? out.write(to: url, options: .atomic)
    }

    /// Number of swipes stored.
    public static func count() -> Int {
        queue.sync {
            guard let url, let data = try? Data(contentsOf: url) else { return 0 }
            return data.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        }
    }

    /// A dated copy for the share sheet, so the export doesn't change while it's sent.
    public static func exportCopy() -> URL? {
        queue.sync {
            guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd-HHmm"
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("swibe-swipes-\(f.string(from: Date())).jsonl")
            try? FileManager.default.removeItem(at: copy)
            do { try FileManager.default.copyItem(at: url, to: copy) } catch { return nil }
            return copy
        }
    }

    public static func clear() {
        queue.sync {
            if let url { try? FileManager.default.removeItem(at: url) }
        }
    }
}
