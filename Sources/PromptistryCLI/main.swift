import Foundation
import PromptistryKit

// promptistry — CLI companion to the Promptistry menu bar app.
// Commands: backfill, scan, search, export, probe, doctor, install-agent, uninstall-agent

let args = Array(CommandLine.arguments.dropFirst())

func usage() -> Never {
    print("""
    promptistry — terminal AI prompt clipper

    USAGE:
      promptistry backfill                 Import existing history (asks per tool)
      promptistry scan                     Incremental ingest of new prompts
      promptistry search <query> [--tool ID] [--limit N] [--copy]
      promptistry export [--tool ID]       Dump prompts as JSON to stdout
      promptistry probe <file.jsonl>       Analyze an unknown log; draft a manifest
      promptistry doctor                   Adapter status, drift check, store health
      promptistry install-agent            LaunchAgent: scan every 5 minutes
      promptistry uninstall-agent          Remove the LaunchAgent
    """)
    exit(64)
}

func manifestDir() throws -> URL {
    // Seed from the Manifests directory next to the executable or the repo.
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let candidates = [
        exe.deletingLastPathComponent().appendingPathComponent("Manifests"),
        exe.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Manifests"),
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Manifests"),
    ]
    let seed = candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    return try ManifestLoader.runtimeDirectory(seedFrom: seed)
}

func openStore() throws -> Store {
    try Store(keyProvider: KeychainKeyProvider())
}

func withLockedStore<T>(_ body: (Store) throws -> T) throws -> T {
    try StoreLock.acquire()
    defer { StoreLock.release() }
    let store = try openStore()
    let result = try body(store)
    try store.flush()
    return result
}

func flag(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func iso(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }
func day(_ d: Date) -> String {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: d)
}

// MARK: - Commands

func cmdScan() throws {
    let manifests = try ManifestLoader.load(from: try manifestDir())
    var config = Config.load()
    try withLockedStore { store in
        let engine = IngestEngine(store: store,
                                  redactor: Redactor(extraPatterns: config.redactionPatterns),
                                  isDenied: { config.isDenied(project: $0) })
        for m in manifests where config.tools[m.id]?.isEnabled ?? true {
            // First sight of an unconfigured tool: capture from now, don't backfill silently.
            if config.tools[m.id] == nil {
                config.tools[m.id] = Config.ToolConfig(since: Date())
                try config.save()
            }
            let since = config.since(for: m.id, firstSeenFallback: Date.distantFuture)
            let stats = try engine.scan(m, since: since)
            if stats.inserted > 0 || stats.duplicates > 0 {
                print("\(m.id): +\(stats.inserted) new, \(stats.duplicates) seen, \(stats.excluded) excluded")
            }
        }
        print("total prompts: \(try store.count())")
    }
}

func cmdBackfill() throws {
    let manifests = try ManifestLoader.load(from: try manifestDir())
    var config = Config.load()
    print("Scanning for existing prompt history…\n")

    // Dry-run pass into throwaway in-memory stores: nothing written yet.
    struct Candidate {
        let manifest: ToolManifest
        let found: Int
        let excluded: Int
        let range: (Date, Date)?
    }
    var candidates: [Candidate] = []
    for m in manifests {
        let probeStore = try Store(url: URL(fileURLWithPath: "/nonexistent/probe"),
                                   keyProvider: EphemeralKeyProvider())
        let engine = IngestEngine(store: probeStore)
        let stats = try engine.scan(m)
        let prompts = try probeStore.search("", limit: 1_000_000)
        let range: (Date, Date)? = prompts.isEmpty ? nil :
            (prompts.map(\.firstSeen).min()!, prompts.map(\.lastSeen).max()!)
        candidates.append(Candidate(manifest: m, found: stats.inserted,
                                    excluded: stats.excluded, range: range))
    }

    for c in candidates {
        let m = c.manifest
        let status = m.status ?? "unknown"
        if m.resolveRoot() == nil {
            print("  \(m.name) [\(status)]: not installed — skipping")
            continue
        }
        if c.found == 0 {
            print("  \(m.name) [\(status)]: no history found")
            continue
        }
        let rangeStr = c.range.map { "\(day($0.0)) → \(day($0.1))" } ?? ""
        print("  \(m.name) [\(status)]: \(c.found) prompts, \(rangeStr) (\(c.excluded) synthetic excluded)")
        print("    import? [y/N] ", terminator: "")
        let answer = readLine()?.lowercased() ?? ""
        if answer.hasPrefix("y") {
            config.tools[m.id] = Config.ToolConfig(since: Date(timeIntervalSince1970: 0))
        } else {
            config.tools[m.id] = Config.ToolConfig(since: Date())
            print("    starting fresh — capturing from now on")
        }
    }
    try config.save()

    print("\nImporting…")
    try withLockedStore { store in
        let engine = IngestEngine(store: store,
                                  redactor: Redactor(extraPatterns: config.redactionPatterns),
                                  isDenied: { config.isDenied(project: $0) })
        for c in candidates where c.manifest.resolveRoot() != nil {
            let since = config.since(for: c.manifest.id, firstSeenFallback: Date())
            let stats = try engine.scan(c.manifest, since: since)
            print("  \(c.manifest.id): imported \(stats.inserted)")
        }
        print("done — \(try store.count()) prompts in the archive")
    }
}

func cmdSearch(_ rest: [String]) throws {
    // Positional words = query; skip flags and their values.
    var positional: [String] = []
    var i = 0
    while i < rest.count {
        let a = rest[i]
        if a == "--tool" || a == "--limit" { i += 2; continue }
        if a == "--copy" { i += 1; continue }
        positional.append(a); i += 1
    }
    let query = positional.joined(separator: " ")
    let tool = flag("--tool", in: rest)
    let limit = flag("--limit", in: rest).flatMap(Int.init) ?? 20
    let copy = rest.contains("--copy")

    let store = try openStore()
    let results = try store.search(query, tool: tool, limit: limit)
    if results.isEmpty { print("no matches"); return }
    for (i, p) in results.enumerated() {
        let firstLine = p.text.split(separator: "\n").first.map(String.init) ?? p.text
        let preview = firstLine.count > 100 ? String(firstLine.prefix(100)) + "…" : firstLine
        print("\(i + 1). [\(p.tool)] \(day(p.lastSeen))  \(preview)")
    }
    if copy, let first = results.first {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
        let pipe = Pipe()
        p.standardInput = pipe
        try p.run()
        pipe.fileHandleForWriting.write(Data(first.text.utf8))
        pipe.fileHandleForWriting.closeFile()
        p.waitUntilExit()
        print("\ncopied #1 to clipboard")
    }
}

func cmdExport(_ rest: [String]) throws {
    let tool = flag("--tool", in: rest)
    let store = try openStore()
    let results = try store.search("", tool: tool, limit: 1_000_000)
    let objs: [[String: Any]] = results.map {
        ["tool": $0.tool, "text": $0.text, "firstSeen": iso($0.firstSeen),
         "lastSeen": iso($0.lastSeen), "occurrences": $0.occurrences,
         "project": $0.project as Any, "session": $0.session as Any]
    }
    let data = try JSONSerialization.data(withJSONObject: objs, options: [.prettyPrinted])
    FileHandle.standardOutput.write(data)
    print("")
}

func cmdProbe(_ rest: [String]) throws {
    guard let path = rest.first else { usage() }
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    guard let data = try? Data(contentsOf: url) else {
        print("cannot read \(path)"); exit(1)
    }
    // Sample up to 200 lines; collect string-valued dotted paths with length stats.
    var fieldStats: [String: (count: Int, totalLen: Int, distinct: Set<Int>)] = [:]
    var lines = 0
    func walk(_ value: Any, path: String) {
        if let s = value as? String {
            var e = fieldStats[path] ?? (0, 0, [])
            e.count += 1; e.totalLen += s.count; e.distinct.insert(s.hashValue)
            fieldStats[path] = e
        } else if let d = value as? [String: Any] {
            for (k, v) in d { walk(v, path: path.isEmpty ? k : "\(path).\(k)") }
        } else if let a = value as? [Any] {
            for v in a.prefix(3) { walk(v, path: path) }
        }
    }
    for line in data.split(separator: UInt8(ascii: "\n")).prefix(200) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) else { continue }
        lines += 1
        walk(obj, path: "")
    }
    print("sampled \(lines) records\n")
    print("prompt-text candidates (long, varied string fields):")
    struct FieldCandidate {
        let path: String
        let avg: Double
        let count: Int
        let variety: Int
    }
    var ranked: [FieldCandidate] = []
    for (path, s) in fieldStats {
        let avg = Double(s.totalLen) / Double(s.count)
        let variety = s.distinct.count
        if avg > 10 && variety > 1 {
            ranked.append(FieldCandidate(path: path, avg: avg, count: s.count, variety: variety))
        }
    }
    ranked.sort { $0.avg * Double($0.variety) > $1.avg * Double($1.variety) }
    for c in ranked.prefix(8) {
        let pathPadded = c.path.padding(toLength: max(40, c.path.count), withPad: " ", startingAt: 0)
        print("  \(pathPadded) avg \(Int(c.avg)) chars, \(c.count) records, \(c.variety) distinct")
    }
    if let best = ranked.first {
        print("""

        draft manifest source:
          {
            "glob": "\(url.lastPathComponent)",
            "format": "jsonl",
            "text": "\(best.path)"
          }
        add "match" conditions from discriminator fields (short, few distinct values).
        """)
    }
}

func cmdDoctor() throws {
    let dir = try manifestDir()
    let manifests = try ManifestLoader.load(from: dir)
    let config = Config.load()
    print("manifests: \(dir.path)")
    for m in manifests {
        guard let root = m.resolveRoot() else {
            print("  \(m.id) [\(m.status ?? "?")]: tool not installed")
            continue
        }
        var fileCount = 0
        for s in m.sources {
            if s.format == "sqlite" {
                if let p = s.path,
                   FileManager.default.fileExists(atPath: root.appendingPathComponent(p).path) {
                    fileCount += 1
                }
            } else if let g = s.glob {
                fileCount += Glob.matchCount(root: root, pattern: g)
            }
        }
        let cfg = config.tools[m.id]
        let sinceStr = cfg?.since.map { $0.timeIntervalSince1970 == 0 ? "backfilled" : "since \(day($0))" } ?? "unconfigured"
        let drift = fileCount == 0 ? "  ⚠️ no files match — format drift or empty history" : ""
        print("  \(m.id) [\(m.status ?? "?")]: root \(root.path), \(fileCount) log files, \(sinceStr)\(drift)")
    }
    do {
        let store = try openStore()
        print("store: \(try store.count()) prompts")
        for (tool, count) in try store.tools() { print("  \(tool): \(count)") }
    } catch {
        print("store: not readable (\(error))")
    }
    let size = (try? FileManager.default.attributesOfItem(atPath: PromptistryPaths.store.path)[.size] as? Int64) ?? 0
    if size > 0 { print("store size: \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))") }
}

let agentPlist = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/LaunchAgents/com.promptistry.scan.plist")

func cmdInstallAgent() throws {
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
      <key>Label</key><string>com.promptistry.scan</string>
      <key>ProgramArguments</key><array>
        <string>\(exe)</string><string>scan</string>
      </array>
      <key>StartInterval</key><integer>300</integer>
      <key>StandardErrorPath</key><string>/tmp/promptistry-scan.err</string>
    </dict></plist>
    """
    try FileManager.default.createDirectory(at: agentPlist.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try plist.write(to: agentPlist, atomically: true, encoding: .utf8)
    _ = try? Process.run(URL(fileURLWithPath: "/bin/launchctl"),
                         arguments: ["load", agentPlist.path])
    print("installed — scans every 5 minutes (\(agentPlist.path))")
}

func cmdUninstallAgent() throws {
    _ = try? Process.run(URL(fileURLWithPath: "/bin/launchctl"),
                         arguments: ["unload", agentPlist.path])
    try? FileManager.default.removeItem(at: agentPlist)
    print("removed")
}

// MARK: - Dispatch

do {
    switch args.first {
    case "scan": try cmdScan()
    case "backfill": try cmdBackfill()
    case "search": try cmdSearch(Array(args.dropFirst()))
    case "export": try cmdExport(Array(args.dropFirst()))
    case "probe": try cmdProbe(Array(args.dropFirst()))
    case "doctor": try cmdDoctor()
    case "install-agent": try cmdInstallAgent()
    case "uninstall-agent": try cmdUninstallAgent()
    default: usage()
    }
} catch let e as PromptistryError {
    FileHandle.standardError.write(Data("error: \(e)\n".utf8))
    if case .locked = e {
        FileHandle.standardError.write(Data("(is the Promptistry app running? quit it or wait)\n".utf8))
    }
    exit(1)
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
