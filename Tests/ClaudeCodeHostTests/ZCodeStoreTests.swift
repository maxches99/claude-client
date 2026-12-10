#if os(macOS)
import XCTest
@testable import ClaudeCodeHost
import ClaudeRemoteCore

final class ZCodeStoreTests: XCTestCase {
    func testReadsSessionsAndTranscriptFromDatabase() throws {
        let path = NSTemporaryDirectory() + UUID().uuidString + ".sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [path, """
        CREATE TABLE session(id TEXT,title TEXT,directory TEXT,time_updated INTEGER,time_deleted INTEGER,time_archived INTEGER);
        CREATE TABLE message(id TEXT,session_id TEXT,data TEXT,sequence INTEGER,time_created INTEGER);
        CREATE TABLE part(id TEXT,message_id TEXT,data TEXT,sequence INTEGER,time_created INTEGER);
        INSERT INTO session VALUES('sess_1','Example','/tmp',1700000000000,NULL,NULL);
        INSERT INTO message VALUES('m1','sess_1','{"role":"user","semantics":{"uiVisibility":"visible"}}',1,1);
        INSERT INTO part VALUES('p1','m1','{"type":"text","text":"Hello"}',1,1);
        """]
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let store = ZCodeStore(path: path)
        XCTAssertEqual(store.sessions().first?.agent, .zcode)
        let messages = store.messages(id: "sess_1")
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.parts.first?["text"]?.string, "Hello")
        XCTAssertEqual(ZCodeTranslator.history(messages).first?["message"]?["content"]?.array?.first?["text"]?.string, "Hello")
        XCTAssertTrue(store.messages(id: "sess_1' OR 1=1 --").isEmpty)
    }
}
#endif
