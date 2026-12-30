import Foundation
import SQLite3

/// Stremio only tells macOS that it is playing, not what. It does keep a "Continue Watching"
/// list on this Mac with the name, length and last saved position, so read the newest entry.
/// Read-only, that one list only (never the account data next to it), and nothing leaves the Mac.
enum StremioLibrary {
    struct Entry: Sendable, Equatable {
        var name: String
        var detail: String
        var poster: String
        var duration: Double
        var position: Double
        var savedAt: Date
    }

    static func handles(_ bundle: String?) -> Bool {
        bundle?.lowercased().contains("stremio") == true
    }

    static func latest() -> Entry? {
        guard let bundle = databases().lazy.compactMap(recentList).first,
              let json = try? JSONSerialization.jsonObject(with: bundle) as? [String: Any]
        else { return nil }
        let items = (json["items"] as? [String: Any]).map { Array($0.values) } ?? json["items"] as? [Any] ?? []
        return items.compactMap { ($0 as? [String: Any]).flatMap(entry) }.max { $0.savedAt < $1.savedAt }
    }

    static func entry(_ item: [String: Any]) -> Entry? {
        guard let name = item["name"] as? String, !name.isEmpty,
              let state = item["state"] as? [String: Any],
              let saved = (state["lastWatched"] as? String).flatMap(date)
        else { return nil }
        func seconds(_ key: String) -> Double { ((state[key] as? NSNumber)?.doubleValue ?? 0) / 1000 }
        return Entry(
            name: name,
            detail: episode(state["video_id"] as? String),
            poster: item["poster"] as? String ?? "",
            duration: seconds("duration"),
            position: seconds("timeOffset"),
            savedAt: saved
        )
    }

    /// Series ids end in ":season:episode"; films have no such part.
    private static func episode(_ id: String?) -> String {
        let parts = (id ?? "").split(separator: ":")
        guard parts.count >= 3, let season = Int(parts[parts.count - 2]), let episode = Int(parts[parts.count - 1]) else { return "" }
        return "Season \(season), Episode \(episode)"
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    /// Stremio's web view storage, most recently used first.
    private static func databases() -> [String] {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/WebKit")
        guard let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        var found: [(path: String, date: Date)] = []
        for folder in folders where handles(folder.lastPathComponent) {
            guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for case let file as URL in files where file.lastPathComponent == "localstorage.sqlite3" {
                let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                found.append((file.path, date ?? .distantPast))
            }
        }
        return found.sorted { $0.date > $1.date }.map(\.path)
    }

    private static func recentList(_ path: String) -> Data? {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(database, 200)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, "SELECT value FROM ItemTable WHERE key = 'library_recent'", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW,
              let bytes = sqlite3_column_blob(statement, 0)
        else { return nil }
        let raw = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        // WebKit stores the text as UTF-16.
        return String(data: raw, encoding: .utf16LittleEndian)?.data(using: .utf8)
    }
}
