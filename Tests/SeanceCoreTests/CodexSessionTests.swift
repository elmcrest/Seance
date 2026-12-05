import Foundation
import SQLite3
import Testing
import SeanceCore

@Test func codexDiscoversAndResumesLocalInteractiveRollouts() async throws {
    let files = FileManager.default
    let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: home) }
    let cwd = home.appendingPathComponent("project's ünicode", isDirectory: true)
    let sessions = home.appendingPathComponent("sessions/2026/11/23", isDirectory: true)
    for directory in [cwd, sessions] { try files.createDirectory(at: directory, withIntermediateDirectories: true) }
    func rollout(_ source: Any, directory: URL, root: URL) throws -> UUID {
        let id = UUID()
        let metadata: [String: Any] = ["type": "session_meta", "payload": ["timestamp": "2020-09-13T12:26:40Z", "id": id.uuidString, "cwd": directory.path, "source": source]]
        var data = try JSONSerialization.data(withJSONObject: metadata)
        data.append(10)
        data.append(try JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": ["type": "user_message", "message": "First request"]]))
        try data.write(to: root.appendingPathComponent("rollout-2026-11-23T12-00-00-" + id.uuidString + ".jsonl"))
        return id
    }

    let cli = try rollout("cli", directory: cwd, root: sessions)
    let basename = "rollout-2026-11-23T12-00-00-" + cli.uuidString
    let file = sessions.appendingPathComponent(basename + "_" + UUID().uuidString + ".jsonl")
    try files.moveItem(at: sessions.appendingPathComponent(basename + ".jsonl"), to: file)
    let ide = try rollout("vscode", directory: cwd, root: sessions)
    _ = try rollout("exec", directory: cwd, root: sessions)
    _ = try rollout(["subagent": "review"], directory: cwd, root: sessions)
    _ = try rollout("cli", directory: home.appendingPathComponent("deleted"), root: sessions)
    _ = try rollout("cli", directory: cwd, root: home)

    let provider = CodexSessionProvider(home: home)
    let initial = try await provider.listSessions()
    #expect(Set(initial.map(\.id.sessionID)) == Set([cli, ide].map { $0.uuidString.lowercased() }))
    #expect(initial.allSatisfy { $0.createdAt == Date(timeIntervalSince1970: 1_600_000_000) })
    #expect(initial.allSatisfy { $0.title == "First request" })

    var db: OpaquePointer?
    let dbPath = home.appendingPathComponent("state_5.sqlite").path
    try #require(sqlite3_open(dbPath, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    let sql = """
        CREATE TABLE threads(id TEXT, cwd TEXT, title TEXT, name TEXT, source TEXT, archived INTEGER);
        INSERT INTO threads VALUES ('\(cli)', '\(cwd.path.replacingOccurrences(of: "'", with: "''"))', 'Auto', 'Named session', 'cli', 0);
        INSERT INTO threads VALUES ('\(ide)', '/', 'Archived', NULL, 'vscode', 1);
        ALTER TABLE threads ADD COLUMN created_at INTEGER;
        ALTER TABLE threads ADD COLUMN updated_at_ms INTEGER;
        UPDATE threads SET created_at=1600000000, updated_at_ms=1600000100500;
        """
    try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    let listed = try await provider.listSessions()
    #expect(listed.count == 1)
    let session = try #require(listed.first)
    #expect(session.title == "Named session")
    #expect(session.createdAt == Date(timeIntervalSince1970: 1_600_000_000))
    #expect(session.modifiedAt == Date(timeIntervalSince1970: 1_600_000_100.5))
    let launch = try provider.launch(for: session)
    #expect(launch.executable == "codex")
    #expect(launch.arguments == ["resume", cli.uuidString.lowercased()])
    #expect(launch.directory.path == cwd.path)

    // While the index cannot be read, an archived conversation must not reappear.
    try #require(sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
    await #expect(throws: NSError.self) { try await provider.listSessions() }
    try #require(sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK)
    #expect(try await provider.listSessions().count == 1)

    // A Codex process can open the rollout after the picker has loaded.
    let codex = home.appendingPathComponent("codex")
    try files.copyItem(at: URL(fileURLWithPath: "/bin/cat"), to: codex)
    let process = Process()
    process.executableURL = codex
    let input = Pipe()
    process.standardInput = input
    let rolloutHandle = try FileHandle(forWritingTo: file)
    defer { try? rolloutHandle.close() }
    // Holding a transcript for reading (for example, to preview it) is not a live writer.
    let reader = Process()
    reader.executableURL = codex
    let readerInput = Pipe()
    reader.standardInput = readerInput
    let readHandle = try FileHandle(forReadingFrom: file)
    defer { try? readHandle.close() }
    reader.standardError = readHandle
    try reader.run()
    defer { try? readerInput.fileHandleForWriting.close(); reader.waitUntilExit() }
    #expect(try await provider.listSessions().count == 1)
    #expect(try provider.launch(for: session).executable == "codex")

    process.standardOutput = rolloutHandle
    try process.run()
    defer { try? input.fileHandleForWriting.close(); process.waitUntilExit() }
    #expect(try await provider.listSessions().isEmpty)
    #expect(throws: NSError.self) { try provider.launch(for: session) }
    try input.fileHandleForWriting.close()
    process.waitUntilExit()
    #expect(try provider.launch(for: session).executable == "codex")

    // A broken index cannot vouch for the visibility of any rollout.
    try #require(sqlite3_exec(db, "DROP TABLE threads", nil, nil, nil) == SQLITE_OK)
    await #expect(throws: NSError.self) { try await provider.listSessions() }
    // Restoring an already open conversation falls back to its rollout file.
    let restoring = CodexSessionProvider(home: home, toleratesUnreadableIndex: true)
    #expect(try await restoring.listSessions().contains { $0.id == session.id })

    try files.removeItem(at: cwd)
    #expect(throws: CocoaError.self) { try provider.launch(for: session) }
}

@Test func compressedCodexRolloutsUseIndexedMetadata() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let sessions = home.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let id = UUID(), archived = UUID()
    for thread in [id, archived, UUID()] {
        let compressed = sessions.appendingPathComponent("rollout-test-" + thread.uuidString + ".jsonl.zst")
        try Data().write(to: compressed)
    }
    // A valid compressed rollout without an index or thread row.
    let unindexed = sessions.appendingPathComponent("rollout-test-11111111-2222-4333-8444-555555555555.jsonl.zst")
    let frame = try #require(Data(base64Encoded: "KLUv/QRYBQQAoggbGnDHOvBRQ9R9GTdyLvm/KlGcdDFo881VoSssc/pBJ9fGLw+yQHv8AtkNVh/fWLtHivhVjEUK+b4cMKcFVrcD87E7mNVnUYHrYwJSShUQQRAKpZQSGljdnBt1W/BgVuLjJY8UD7rdr9VPGOkmBgAtUgrLVhpSxgadAwOSAT1yoHFJ"))
    try frame.write(to: unindexed)
    let provider = CodexSessionProvider(home: home)
    #expect(try await provider.listSessions().map(\.title) == ["Recovered conversation"])

    var db: OpaquePointer?
    try #require(sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    let query = """
        CREATE TABLE threads(id TEXT, cwd TEXT, title TEXT, source TEXT, archived INTEGER);
        INSERT INTO threads VALUES ('\(id)', '/', 'Compressed conversation', 'cli', 0);
        INSERT INTO threads VALUES ('\(archived)', '/', 'Archived conversation', 'cli', 1);
        """
    try #require(sqlite3_exec(db, query, nil, nil, nil) == SQLITE_OK)
    let listed = try await provider.listSessions()
    #expect(Set(listed.map(\.title)) == ["Compressed conversation", "Recovered conversation"])
    let found = try #require(listed.first { $0.title == "Compressed conversation" })
    #expect(try provider.launch(for: found).arguments == ["resume", id.uuidString.lowercased()])
}

@Test func codexDiscoveryBeforeDuringAndAfterAWALWriter() async throws {
    let files = FileManager.default
    let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let sessions = home.appendingPathComponent("sessions")
    try files.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: home) }
    let id = UUID()
    try Data().write(to: sessions.appendingPathComponent("rollout-test-\(id).jsonl.zst"))
    let path = home.appendingPathComponent("state_5.sqlite").path
    func write(_ sql: String, whileOpen: () async throws -> Void) async throws {
        var db: OpaquePointer?
        try #require(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var persistWAL: Int32 = 0
        try #require(sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &persistWAL) == SQLITE_OK)
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        try await whileOpen()
    }
    try await write("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE threads(id TEXT, cwd TEXT, title TEXT, source TEXT, archived INTEGER);
        INSERT INTO threads VALUES ('\(id)', '/', 'Checkpointed title', 'cli', 0);
        """) {}
    try #require(!files.fileExists(atPath: path + "-wal"))
    let provider = CodexSessionProvider(home: home)
    #expect(try await provider.listSessions().map(\.title) == ["Checkpointed title"])
    try await write("UPDATE threads SET archived=1") {
        try #require(files.fileExists(atPath: path + "-wal"))
        #expect(try await provider.listSessions().isEmpty)
    }
    #expect(try await provider.listSessions().isEmpty)
}
