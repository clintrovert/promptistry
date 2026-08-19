import Foundation
import PromptistryKit
import SQLite3

// Minimal test harness — XCTest doesn't ship with Command Line Tools.
// Run with `swift run ptests`; exits 1 on any failure.

var failures = 0
var current = ""

enum Err: Error { case msg(String) }

func check(_ cond: Bool, _ msg: String, file: String = #fileID, line: Int = #line) {
    if !cond {
        failures += 1
        print("  ✗ [\(current)] \(msg) (\(file):\(line))")
    }
}

func checkEqual<T: Equatable>(_ a: T, _ b: T, _ msg: String = "", line: Int = #line) {
    check(a == b, "\(msg) — expected \(b), got \(a)", line: line)
}

func test(_ name: String, _ body: () throws -> Void) {
    current = name
    do {
        try body()
        print("✓ \(name)")
    } catch {
        failures += 1
        print("✗ \(name) threw: \(error)")
    }
}

// Repo layout, located from this source file: Sources/PromptistryTests/main.swift
let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let fixtures = repoRoot.appendingPathComponent("Tests/Fixtures")
let manifestsDir = repoRoot.appendingPathComponent("Manifests")

func tempStoreURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("pbtest-\(UUID().uuidString).enc")
}

func manifest(_ id: String) throws -> ToolManifest {
    let all = try ManifestLoader.load(from: manifestsDir)
    guard let m = all.first(where: { $0.id == id }) else {
        throw NSError(domain: "test", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "no manifest \(id)"])
    }
    return m
}

func scanFixture(_ id: String, store: Store) throws -> IngestEngine.Stats {
    let root = fixtures.appendingPathComponent(id).path
    return try IngestEngine(store: store).scan(try manifest(id), rootOverride: root)
}

// MARK: - Manifests

test("all manifests parse") {
    let all = try ManifestLoader.load(from: manifestsDir)
    checkEqual(all.map(\.id).sorted(), ["claude", "codex", "gemini", "grok", "kimi", "opencode"])
    for m in all { check(!m.sources.isEmpty, "\(m.id) has no sources") }
}

// MARK: - Adapters

test("claude: history + transcripts, filters, redaction") {
    let url = tempStoreURL(); defer { try? FileManager.default.removeItem(at: url) }
    let store = try Store(url: url, keyProvider: EphemeralKeyProvider())
    _ = try scanFixture("claude", store: store)
    let texts = try store.search("", limit: 100).map(\.text)
    check(texts.contains("can you uninstall gstack"), "history prompt missing")
    check(!texts.contains("/model"), "slash command should be excluded")
    check(texts.contains("refactor the auth middleware to use sessions"), "transcript prompt missing")
    check(!texts.contains { $0 == "ok" }, "tool_result content leaked")
    check(!texts.contains("subagent internal instruction"), "sidechain leaked")
    check(!texts.contains { $0.contains("<command-name>") }, "command wrapper leaked")
    check(!texts.contains { $0.hasPrefix("<task-notification") }, "task notification leaked")
    check(texts.contains("also add rate limiting"), "text part of mixed content missing")
    let secretRow = texts.first { $0.contains("flaky login test") }
    check(secretRow != nil, "redacted prompt missing entirely")
    check(secretRow?.contains("sk-proj-abc123def456ghi789jkl") == false, "raw secret stored!")
    check(secretRow?.contains("«redacted:sk-token»") == true, "no redaction marker")
}

test("codex: synthetic assessment excluded, session from filename, iso timestamp") {
    let url = tempStoreURL(); defer { try? FileManager.default.removeItem(at: url) }
    let store = try Store(url: url, keyProvider: EphemeralKeyProvider())
    let stats = try scanFixture("codex", store: store)
    let prompts = try store.search("", limit: 100)
    checkEqual(prompts.count, 2, "prompt count")
    check(prompts.map(\.text).contains("can you find the env file for the e2e tests"), "real prompt missing")
    check(!prompts.map(\.text).contains { $0.hasPrefix("The following is the Codex agent history") },
          "synthetic assessment leaked")
    checkEqual(stats.excluded, 1, "excluded count")
    checkEqual(prompts.first?.session, "019f92c0-57be-76a3-bc48-e3180d1e42e4", "session id")
    let first = prompts.first { $0.text.hasPrefix("can you find") }!
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    let c = cal.dateComponents([.year, .month, .day], from: first.firstSeen)
    check(c.year == 2026 && c.month == 7 && c.day == 24, "iso8601 timestamp not parsed: \(c)")
}

test("grok: user chunks kept, agent-authored marker excluded") {
    let url = tempStoreURL(); defer { try? FileManager.default.removeItem(at: url) }
    let store = try Store(url: url, keyProvider: EphemeralKeyProvider())
    let stats = try scanFixture("grok", store: store)
    let prompts = try store.search("", limit: 100)
    checkEqual(prompts.map(\.text).sorted(),
               ["add dark mode to the settings screen", "now wire it to the theme toggle"])
    checkEqual(stats.excluded, 1, "agent-authored message must be excluded")
    checkEqual(prompts.first?.session, "8f14e45f-ceea-4677-a1b2-c3d4e5f60718", "session")
    checkEqual(prompts.first?.project, "-Users-test-myapp", "project")
}

test("kimi: turn.prompt/steer with user origin only") {
    let url = tempStoreURL(); defer { try? FileManager.default.removeItem(at: url) }
    let store = try Store(url: url, keyProvider: EphemeralKeyProvider())
    _ = try scanFixture("kimi", store: store)
    let texts = try store.search("", limit: 100).map(\.text)
    checkEqual(texts.sorted(),
               ["focus on the database layer", "profile the startup time and find the bottleneck"])
    check(!texts.contains("synthetic subagent task"), "non-user origin leaked")
}

test("gemini: user records, string and part-array content") {
    let url = tempStoreURL(); defer { try? FileManager.default.removeItem(at: url) }
    let store = try Store(url: url, keyProvider: EphemeralKeyProvider())
    _ = try scanFixture("gemini", store: store)
    let texts = try store.search("", limit: 100).map(\.text)
    checkEqual(texts.sorted(),
               ["add a healthcheck endpoint", "scaffold a fastapi service with docker"])
}

test("opencode: sqlite source, subagent + non-text filtered, cursor incremental") {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pbtest-oc-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    // Build a miniature opencode.db matching the real 1.18 schema subset.
    var db: OpaquePointer?
    let dbPath = dir.appendingPathComponent("opencode.db").path
    guard sqlite3_open(dbPath, &db) == SQLITE_OK else { throw Err.msg("open fixture db") }
    func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw Err.msg("sql failed: \(sql) — \(String(cString: sqlite3_errmsg(db)))")
        }
    }
    try exec("""
        CREATE TABLE session(id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT NOT NULL);
        CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT NOT NULL,
                             time_created INTEGER NOT NULL, data TEXT NOT NULL);
        CREATE TABLE part(id TEXT PRIMARY KEY, message_id TEXT NOT NULL,
                          session_id TEXT NOT NULL, data TEXT NOT NULL);
        INSERT INTO session VALUES('ses_main', NULL, '/Users/test/myapp');
        INSERT INTO session VALUES('ses_sub', 'ses_main', '/Users/test/myapp');
        INSERT INTO message VALUES('m1','ses_main',1000,'{"role":"user"}');
        INSERT INTO message VALUES('m2','ses_main',2000,'{"role":"assistant"}');
        INSERT INTO message VALUES('m3','ses_sub',3000,'{"role":"user"}');
        INSERT INTO part VALUES('p1','m1','ses_main','{"type":"text","text":"deploy the staging env"}');
        INSERT INTO part VALUES('p2','m1','ses_main','{"type":"file","filename":"a.png"}');
        INSERT INTO part VALUES('p3','m2','ses_main','{"type":"text","text":"assistant reply"}');
        INSERT INTO part VALUES('p4','m3','ses_sub','{"type":"text","text":"subagent internal prompt"}');
        """)
    sqlite3_close(db)

    let url = tempStoreURL(); defer { try? FileManager.default.removeItem(at: url) }
    let store = try Store(url: url, keyProvider: EphemeralKeyProvider())
    let engine = IngestEngine(store: store)
    let m = try manifest("opencode")
    var stats = try engine.scan(m, rootOverride: dir.path)
    let prompts = try store.search("", limit: 10)
    checkEqual(prompts.map(\.text), ["deploy the staging env"], "only main-session user text")
    checkEqual(prompts.first?.session, "ses_main", "session column")
    checkEqual(prompts.first?.project, "/Users/test/myapp", "project column")
    checkEqual(stats.inserted, 1)

    // Cursor: rescan ingests nothing; a later row is picked up.
    stats = try engine.scan(m, rootOverride: dir.path)
    checkEqual(stats.inserted + stats.duplicates, 0, "cursor did not hold")
    guard sqlite3_open(dbPath, &db) == SQLITE_OK else { throw Err.msg("reopen fixture db") }
    try exec("""
        INSERT INTO message VALUES('m4','ses_main',4000,'{"role":"user"}');
        INSERT INTO part VALUES('p5','m4','ses_main','{"type":"text","text":"now run the smoke tests"}');
        """)
    sqlite3_close(db)
    stats = try engine.scan(m, rootOverride: dir.path)
    checkEqual(stats.inserted, 1, "new row after cursor")
    checkEqual(try store.count(), 2)
}

// MARK: - Redaction

test("redactor patterns") {
    let r = Redactor()
    let cases: [(String, String)] = [
        ("my key is sk-proj-abc123def456ghi789jkl ok", "sk-token"),
        ("token ghp_ABCDEFGHIJKLMNOPQRSTuvwxyz012345", "github-token"),
        ("aws AKIAIOSFODNN7EXAMPLE here", "aws-key"),
        ("auth Bearer abcdefghijklmnopqrstuvwxyz123456", "bearer"),
        ("-----BEGIN RSA PRIVATE KEY-----\nMIIabc\n-----END RSA PRIVATE KEY-----", "private-key"),
        ("export DB_PASSWORD=supersecret123", "env-secret"),
    ]
    for (input, rule) in cases {
        let out = r.redact(input)
        check(out.hits.keys.contains(rule), "\(rule) not hit")
        check(out.text.contains("«redacted:\(rule)»"), "no marker for \(rule)")
    }
    checkEqual(r.redact("DB_PASSWORD=supersecret123").text, "DB_PASSWORD=«redacted:env-secret»")
    let clean = r.redact("just a normal prompt about testing")
    check(clean.hits.isEmpty && clean.text == "just a normal prompt about testing", "clean text mangled")
}

// MARK: - Store

test("dedupe and occurrences") {
    let url = tempStoreURL(); defer { try? FileManager.default.removeItem(at: url) }
    let store = try Store(url: url, keyProvider: EphemeralKeyProvider())
    let now = Date()
    check(try store.insert(NewPrompt(tool: "t", text: "same prompt", timestamp: now,
                                     project: nil, session: nil)), "first insert")
    check(!(try store.insert(NewPrompt(tool: "t", text: "  same prompt \n",
                                       timestamp: now.addingTimeInterval(60),
                                       project: nil, session: nil))), "dup insert returned true")
    let rows = try store.search("", limit: 10)
    checkEqual(rows.count, 1)
    checkEqual(rows[0].occurrences, 2)
    check(try store.insert(NewPrompt(tool: "u", text: "same prompt", timestamp: now,
                                     project: nil, session: nil)), "cross-tool dedupe too eager")
}

test("fts search + prefix + fallback") {
    let url = tempStoreURL(); defer { try? FileManager.default.removeItem(at: url) }
    let store = try Store(url: url, keyProvider: EphemeralKeyProvider())
    _ = try store.insert(NewPrompt(tool: "t", text: "refactor the auth middleware",
                                   timestamp: Date(), project: nil, session: nil))
    _ = try store.insert(NewPrompt(tool: "t", text: "write unit tests for parser",
                                   timestamp: Date(), project: nil, session: nil))
    checkEqual(try store.search("auth").count, 1)
    checkEqual(try store.search("refac").count, 1, "prefix match")
    checkEqual(try store.search("nothing-here").count, 0)
    checkEqual(try store.search("").count, 2)
}

test("encrypted at rest, reopen, wrong key") {
    let url = tempStoreURL(); defer { try? FileManager.default.removeItem(at: url) }
    let key = EphemeralKeyProvider()
    let sentinel = "SENTINEL-the-launch-code-prompt"
    do {
        let store = try Store(url: url, keyProvider: key)
        _ = try store.insert(NewPrompt(tool: "t", text: sentinel, timestamp: Date(),
                                       project: nil, session: nil))
        try store.flush()
    }
    let blob = try Data(contentsOf: url)
    check(blob.range(of: Data(sentinel.utf8)) == nil, "plaintext leaked into on-disk store")
    let reopened = try Store(url: url, keyProvider: key)
    checkEqual(try reopened.search("sentinel").count, 1, "reopen lost data")
    do {
        _ = try Store(url: url, keyProvider: EphemeralKeyProvider())
        check(false, "wrong key should throw")
    } catch {}
}

test("incremental offsets: only new lines on rescan") {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pbtest-inc-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let log = dir.appendingPathComponent("history.jsonl")
    try (#"{"display":"first","timestamp":1787103152160,"project":"/p","sessionId":"s"}"# + "\n")
        .write(to: log, atomically: true, encoding: .utf8)

    let url = tempStoreURL(); defer { try? FileManager.default.removeItem(at: url) }
    let store = try Store(url: url, keyProvider: EphemeralKeyProvider())
    let engine = IngestEngine(store: store)
    let m = try manifest("claude")
    var stats = try engine.scan(m, rootOverride: dir.path)
    checkEqual(stats.inserted, 1, "first scan")

    let handle = try FileHandle(forWritingTo: log)
    try handle.seekToEnd()
    handle.write(Data((#"{"display":"second","timestamp":1787103152161,"project":"/p","sessionId":"s"}"# + "\n").utf8))
    try handle.close()
    stats = try engine.scan(m, rootOverride: dir.path)
    checkEqual(stats.inserted, 1, "rescan inserted")
    checkEqual(stats.duplicates, 0, "offset tracking re-read old lines")
    checkEqual(try store.count(), 2)
}

test("denylist blocks project prompts") {
    var config = Config()
    config.denylist = ["/Users/test/secret-project**"]
    check(config.isDenied(project: "/Users/test/secret-project"), "exact")
    check(config.isDenied(project: "/Users/test/secret-project/sub"), "subpath")
    check(!config.isDenied(project: "/Users/test/other"), "other project")
    check(!config.isDenied(project: nil), "nil project")

    // End-to-end: a denied claude fixture prompt never lands in the store.
    let url = tempStoreURL(); defer { try? FileManager.default.removeItem(at: url) }
    let store = try Store(url: url, keyProvider: EphemeralKeyProvider())
    var dcfg = Config(); dcfg.denylist = ["/Users/test/myapp**"]
    let engine = IngestEngine(store: store, isDenied: { dcfg.isDenied(project: $0) })
    _ = try engine.scan(try manifest("claude"),
                        rootOverride: fixtures.appendingPathComponent("claude").path)
    checkEqual(try store.count(), 0, "denied project prompts were stored")
}

test("glob patterns") {
    let re = Glob.compile("sessions/**/rollout-*.jsonl")!
    func matches(_ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
    check(matches("sessions/2026/07/24/rollout-abc.jsonl"), "deep")
    check(matches("sessions/rollout-abc.jsonl"), "zero-depth **")
    check(!matches("sessions/2026/other-abc.jsonl"), "wrong name")
    check(!matches("elsewhere/rollout-abc.jsonl"), "wrong root")
}

// MARK: - Summary

if failures > 0 {
    print("\n\(failures) FAILURE(S)")
    exit(1)
}
print("\nall tests passed")
