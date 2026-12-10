#if os(macOS)
import Foundation
import ClaudeRemoteCore

/// Read-only access to ZCode's local session database. Never opens it for writing.
struct ZCodeStore {
    let path: String
    init(path: String = NSHomeDirectory() + "/.zcode/cli/db/db.sqlite") { self.path = path }
    var available: Bool { FileManager.default.fileExists(atPath: path) }

    private func query(_ sql: String) -> [[String: Any]] {
        guard available else { return [] }
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-readonly", "-json", path, sql]
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return [] }
            return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        } catch { return [] }
    }

    func sessions() -> [SessionSummary] {
        query("SELECT id,title,directory,time_updated FROM session WHERE time_deleted IS NULL AND time_archived IS NULL ORDER BY time_updated DESC LIMIT 500") .compactMap { row in
            guard let id = row["id"] as? String, let title = row["title"] as? String,
                  let cwd = row["directory"] as? String, let time = row["time_updated"] as? Double else { return nil }
            return SessionSummary(id: id, title: title, cwd: cwd, updatedAt: Date(timeIntervalSince1970: time / 1000), origin: .stored, status: .unknown, entrypoint: "zcode-app", agent: .zcode)
        }
    }

    func messages(id: String) -> [ZCodeTranslator.Message] {
        // Quoting the identifier prevents it from changing the query.
        let id = id.replacingOccurrences(of: "'", with: "''")
        let rows = query("SELECT m.id, m.data, (SELECT json_group_array(json_object('id', p.id, 'data', json(p.data))) FROM (SELECT * FROM part WHERE message_id=m.id ORDER BY sequence, time_created, id) p) AS parts FROM message m WHERE m.session_id='\(id)' ORDER BY m.sequence, m.time_created, m.id")
        return rows.compactMap { row in
            guard let id = row["id"] as? String, let raw = row["data"] as? String,
                  case .object(var data) = try? JSONValue.parse(raw) else { return nil }
            data["id"] = .string(id)
            let partsData = (row["parts"] as? String)?.data(using: .utf8) ?? Data("[]".utf8)
            let parts = ((try? JSONSerialization.jsonObject(with: partsData)) as? [[String: Any]] ?? []).compactMap { entry -> JSONValue? in
                guard let id = entry["id"] as? String, let raw = entry["data"],
                      let bytes = try? JSONSerialization.data(withJSONObject: raw),
                      case .object(var value) = try? JSONValue.parse(bytes) else { return nil }
                value["partId"] = .string(id)
                return .object(value)
            }
            return ZCodeTranslator.Message(data: .object(data), parts: parts)
        }
    }
}
#elseif os(Linux)
import Foundation
import ClaudeRemoteCore
struct ZCodeStore {
    var available: Bool { false }
    func sessions() -> [SessionSummary] { [] }
    func messages(id: String) -> [ZCodeTranslator.Message] { [] }
}
#endif
