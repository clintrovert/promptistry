import Foundation
import SQLite3

/// Walks a manifest's sources, parses new records, filters and redacts them,
/// and writes prompts into the store. Incremental: byte offsets per file for
/// jsonl, mtime+size for whole-file json.
public struct IngestEngine {
    public let store: Store
    public let redactor: Redactor
    /// Denylist check on the record's project path; denied prompts are never indexed.
    public let isDenied: (String?) -> Bool

    public struct Stats: Sendable {
        public var filesScanned = 0
        public var recordsMatched = 0
        public var inserted = 0
        public var duplicates = 0
        public var excluded = 0
        public var redactionHits: [String: Int] = [:]
    }

    public init(store: Store, redactor: Redactor = Redactor(),
                isDenied: @escaping (String?) -> Bool = { _ in false }) {
        self.store = store
        self.redactor = redactor
        self.isDenied = isDenied
    }

    /// Scan one tool. `since` drops records older than the cutoff (nil = take all).
    /// `rootOverride` points at a fixture tree in tests.
    @discardableResult
    public func scan(_ manifest: ToolManifest, since: Date? = nil,
                     rootOverride: String? = nil) throws -> Stats {
        var stats = Stats()
        guard let root = manifest.resolveRoot(override: rootOverride) else { return stats }
        for source in manifest.sources {
            if source.format == "sqlite" {
                var files: [URL] = []
                if let rel = source.path {
                    let f = root.appendingPathComponent(rel)
                    if FileManager.default.fileExists(atPath: f.path) { files.append(f) }
                } else if let glob = source.glob {
                    files = Glob.match(root: root, pattern: glob)
                }
                for file in files {
                    stats.filesScanned += 1
                    try scanSQLite(file, manifest: manifest, source: source,
                                   since: since, stats: &stats)
                }
                continue
            }
            guard let glob = source.glob else { continue }
            let files = Glob.match(root: root, pattern: glob)
            for file in files {
                stats.filesScanned += 1
                try scanFile(file, root: root, manifest: manifest, source: source,
                             since: since, stats: &stats)
            }
        }
        return stats
    }

    private func scanFile(_ file: URL, root: URL, manifest: ToolManifest,
                          source: ToolManifest.Source, since: Date?,
                          stats: inout Stats) throws {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: file.path),
              let inode = attrs[.systemFileNumber] as? UInt64 else { return }
        let size = (attrs[.size] as? Int64) ?? 0
        let mtime = (attrs[.modificationDate] as? Date) ?? Date()
        let relPath = String(file.path.dropFirst(root.path.count).drop(while: { $0 == "/" }))

        if source.format == "jsonl" || source.format == "lines" {
            var offset = try store.offset(path: file.path, inode: inode)
            if offset > size { offset = 0 }  // truncated → restart
            guard offset < size else { return }
            guard let handle = try? FileHandle(forReadingFrom: file) else { return }
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            let data = handle.readDataToEndOfFile()
            // Only consume complete lines; a partial trailing line is re-read next scan.
            var consumed = data.count
            if data.last != UInt8(ascii: "\n"),
               let lastNL = data.lastIndex(of: UInt8(ascii: "\n")) {
                consumed = lastNL + 1
            } else if data.last != UInt8(ascii: "\n") {
                consumed = data.count  // no newline at all: whole chunk, best effort
            }
            let chunk = data.prefix(consumed)
            if source.format == "lines" {
                let re = source.linePattern.flatMap { try? NSRegularExpression(pattern: $0) }
                for line in chunk.split(separator: UInt8(ascii: "\n")) {
                    guard let text = String(data: Data(line), encoding: .utf8) else { continue }
                    var captured = text
                    if let re {
                        let range = NSRange(text.startIndex..., in: text)
                        guard let m = re.firstMatch(in: text, range: range), m.numberOfRanges > 1,
                              let r = Range(m.range(at: 1), in: text) else { continue }
                        captured = String(text[r])
                    }
                    processText(captured, relPath: relPath, ts: mtime, manifest: manifest,
                                source: source, since: since, stats: &stats)
                }
            } else {
                for line in chunk.split(separator: UInt8(ascii: "\n")) {
                    guard !line.isEmpty,
                          let obj = try? JSONSerialization.jsonObject(with: Data(line)) else { continue }
                    process(obj, relPath: relPath, mtime: mtime, manifest: manifest,
                            source: source, since: since, stats: &stats)
                }
            }
            try store.setOffset(path: file.path, inode: inode, offset: offset + Int64(consumed))
        } else {
            // Whole-file JSON: skip when unchanged (offset column holds mtime ms).
            let stamp = Int64(mtime.timeIntervalSince1970 * 1000)
            let prev = try store.offset(path: file.path, inode: inode)
            guard stamp != prev else { return }
            guard let data = try? Data(contentsOf: file),
                  let doc = try? JSONSerialization.jsonObject(with: data) else { return }
            var records: [Any] = []
            if let path = source.records, !path.isEmpty {
                if let arr = JSONPath.value(doc, path: path) as? [Any] { records = arr }
            } else if let arr = doc as? [Any] {
                records = arr
            } else {
                records = [doc]
            }
            for r in records {
                process(r, relPath: relPath, mtime: mtime, manifest: manifest,
                        source: source, since: since, stats: &stats)
            }
            try store.setOffset(path: file.path, inode: inode, offset: stamp)
        }
    }

    /// sqlite source: run the manifest's read-only query against the tool's
    /// database, incrementally via a ts_ms cursor persisted in `sources`.
    /// The query's `?` is bound to the last seen cursor (0 on first scan).
    private func scanSQLite(_ file: URL, manifest: ToolManifest,
                            source: ToolManifest.Source, since: Date?,
                            stats: inout Stats) throws {
        guard let query = source.query else { return }
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: file.path),
              let inode = attrs[.systemFileNumber] as? UInt64 else { return }
        let cursor = try store.offset(path: file.path, inode: inode)

        var db: OpaquePointer?
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)  // the tool may be writing (WAL)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        if sqlite3_bind_parameter_count(stmt) >= 1 {
            sqlite3_bind_int64(stmt, 1, cursor)
        }
        var cols: [String: Int32] = [:]
        for i in 0..<sqlite3_column_count(stmt) {
            cols[String(cString: sqlite3_column_name(stmt, i))] = i
        }
        guard let textIdx = cols["text"] else { return }

        func columnString(_ name: String) -> String? {
            guard let i = cols[name], let c = sqlite3_column_text(stmt, i) else { return nil }
            return String(cString: c)
        }

        var newCursor = cursor
        while sqlite3_step(stmt) == SQLITE_ROW {
            var ts = Date()
            if let i = cols["ts_ms"] {
                let ms = sqlite3_column_int64(stmt, i)
                if ms > 0 { ts = Date(timeIntervalSince1970: Double(ms) / 1000) }
                if cols["cursor"] == nil { newCursor = max(newCursor, ms) }
            }
            if let i = cols["cursor"] {
                newCursor = max(newCursor, sqlite3_column_int64(stmt, i))
            }
            guard let c = sqlite3_column_text(stmt, textIdx) else { continue }
            let raw = String(cString: c)
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            stats.recordsMatched += 1
            if let excludes = source.exclude,
               excludes.contains(where: { Self.excluded(raw, rule: $0) }) {
                stats.excluded += 1
                continue
            }
            if let since, ts < since { continue }
            let project = columnString("project")
            if isDenied(project) { continue }
            let redacted = redactor.redact(raw)
            for (k, v) in redacted.hits { stats.redactionHits[k, default: 0] += v }
            if let inserted = try? store.insert(NewPrompt(
                tool: manifest.id, text: redacted.text, timestamp: ts,
                project: project, session: columnString("session"))) {
                if inserted { stats.inserted += 1 } else { stats.duplicates += 1 }
            }
        }
        if newCursor != cursor {
            try store.setOffset(path: file.path, inode: inode, offset: newCursor)
        }
    }

    private func process(_ record: Any, relPath: String, mtime: Date,
                         manifest: ToolManifest, source: ToolManifest.Source,
                         since: Date?, stats: inout Stats) {
        // match conditions
        if let match = source.match {
            for (path, expected) in match {
                guard expected.matches(JSONPath.value(record, path: path)) else { return }
            }
        }
        // text extraction
        guard let textPath = source.text,
              let raw = JSONPath.extractText(JSONPath.value(record, path: textPath)),
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        stats.recordsMatched += 1

        // exclusions (synthetic/machine-authored content)
        if let excludes = source.exclude {
            for rule in excludes where Self.excluded(raw, rule: rule) {
                stats.excluded += 1
                return
            }
        }

        // timestamp
        var ts = mtime
        if let spec = source.timestamp,
           let v = JSONPath.value(record, path: spec.path),
           let parsed = Self.parseTimestamp(v, format: spec.format) {
            ts = parsed
        }
        if let since, ts < since { return }

        // session / project
        var session: String? = source.session.flatMap { JSONPath.value(record, path: $0) as? String }
        if session == nil, let spec = source.sessionFromPath {
            session = Self.extract(from: relPath, spec: spec)
        }
        var project: String? = source.project.flatMap { JSONPath.value(record, path: $0) as? String }
        if project == nil, let spec = source.projectFromPath {
            project = Self.extract(from: relPath, spec: spec)
        }
        if isDenied(project) { return }

        // redact, then store (raw text is dropped here — only redacted persists)
        let redacted = redactor.redact(raw)
        for (k, v) in redacted.hits { stats.redactionHits[k, default: 0] += v }
        do {
            let inserted = try store.insert(NewPrompt(
                tool: manifest.id, text: redacted.text, timestamp: ts,
                project: project, session: session))
            if inserted { stats.inserted += 1 } else { stats.duplicates += 1 }
        } catch {
            // One bad record shouldn't kill the scan.
        }
    }

    /// Shared tail for records whose text is already extracted (lines format).
    private func processText(_ raw: String, relPath: String, ts: Date,
                             manifest: ToolManifest, source: ToolManifest.Source,
                             since: Date?, stats: inout Stats) {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        stats.recordsMatched += 1
        if let excludes = source.exclude,
           excludes.contains(where: { Self.excluded(raw, rule: $0) }) {
            stats.excluded += 1
            return
        }
        if let since, ts < since { return }
        var session: String?
        if let spec = source.sessionFromPath { session = Self.extract(from: relPath, spec: spec) }
        var project: String?
        if let spec = source.projectFromPath { project = Self.extract(from: relPath, spec: spec) }
        if isDenied(project) { return }
        let redacted = redactor.redact(raw)
        for (k, v) in redacted.hits { stats.redactionHits[k, default: 0] += v }
        if let inserted = try? store.insert(NewPrompt(
            tool: manifest.id, text: redacted.text, timestamp: ts,
            project: project, session: session)) {
            if inserted { stats.inserted += 1 } else { stats.duplicates += 1 }
        }
    }

    static func excluded(_ text: String, rule: ToolManifest.Exclude) -> Bool {
        if let p = rule.prefix, text.hasPrefix(p) { return true }
        if let c = rule.contains, text.contains(c) { return true }
        if let r = rule.regex,
           let re = try? NSRegularExpression(pattern: r),
           re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil { return true }
        return false
    }

    static func parseTimestamp(_ value: Any, format: String) -> Date? {
        switch format {
        case "iso8601":
            guard let s = value as? String else { return nil }
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: s) { return d }
            f.formatOptions = [.withInternetDateTime]
            return f.date(from: s)
        case "unixMillis":
            guard let n = value as? NSNumber else { return nil }
            return Date(timeIntervalSince1970: n.doubleValue / 1000)
        case "unixSeconds":
            guard let n = value as? NSNumber else { return nil }
            return Date(timeIntervalSince1970: n.doubleValue)
        default:
            return nil
        }
    }

    static func extract(from relPath: String, spec: ToolManifest.PathExtract) -> String? {
        var value: String?
        if let pattern = spec.regex,
           let re = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(relPath.startIndex..., in: relPath)
            if let m = re.firstMatch(in: relPath, range: range), m.numberOfRanges > 1,
               let r = Range(m.range(at: 1), in: relPath) {
                value = String(relPath[r])
            }
        } else if let idx = spec.component {
            let comps = relPath.split(separator: "/").map(String.init)
            let i = idx >= 0 ? idx : comps.count + idx
            if comps.indices.contains(i) { value = comps[i] }
        }
        if spec.decode == "urlencoded" { value = value?.removingPercentEncoding ?? value }
        return value
    }
}

/// Dotted-path navigation and prompt-text extraction over JSONSerialization values.
enum JSONPath {
    static func value(_ root: Any, path: String) -> Any? {
        guard !path.isEmpty else { return root }
        var cur: Any? = root
        for key in path.split(separator: ".") {
            guard let dict = cur as? [String: Any] else { return nil }
            cur = dict[String(key)]
        }
        return cur
    }

    /// A prompt's text value: a plain string, or an array of parts — bare strings
    /// and `{type: "text", text: ...}` objects contribute; tool_results, images,
    /// and offloaded blobs contribute nothing (which naturally drops non-typed turns).
    static func extractText(_ value: Any?) -> String? {
        switch value {
        case let s as String:
            return s
        case let d as [String: Any]:
            // A single content block, e.g. ACP {type: "text", text: ...}.
            let type = d["type"] as? String
            if let t = d["text"] as? String, type == nil || type == "text" { return t }
            return nil
        case let parts as [Any]:
            var pieces: [String] = []
            for part in parts {
                if let s = part as? String {
                    pieces.append(s)
                } else if let d = part as? [String: Any] {
                    let type = d["type"] as? String
                    if let t = d["text"] as? String, type == nil || type == "text" {
                        pieces.append(t)
                    }
                }
            }
            let joined = pieces.joined(separator: "\n")
            return joined.isEmpty ? nil : joined
        default:
            return nil
        }
    }
}

/// Minimal glob with `**` support, matched against paths relative to a root.
public enum Glob {
    public static func matchCount(root: URL, pattern: String) -> Int {
        match(root: root, pattern: pattern).count
    }

    public static func match(root: URL, pattern: String) -> [URL] {
        guard let regex = compile(pattern) else { return [] }
        let fm = FileManager.default
        // Hidden files are included (aider's history is a dotfile); heavy
        // VCS/dependency dirs are pruned for speed.
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey]) else { return [] }
        let pruned: Set<String> = [".git", "node_modules", ".build", ".venv", "venv"]
        var out: [URL] = []
        for case let url as URL in en {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
               pruned.contains(url.lastPathComponent) {
                en.skipDescendants()
                continue
            }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let rel = String(url.path.dropFirst(root.path.count).drop(while: { $0 == "/" }))
            let range = NSRange(rel.startIndex..., in: rel)
            if regex.firstMatch(in: rel, range: range) != nil { out.append(url) }
        }
        return out.sorted { $0.path < $1.path }
    }

    public static func compile(_ pattern: String) -> NSRegularExpression? {
        var re = "^"
        var i = pattern.startIndex
        while i < pattern.endIndex {
            let c = pattern[i]
            if c == "*" {
                let next = pattern.index(after: i)
                if next < pattern.endIndex, pattern[next] == "*" {
                    // "**/" or trailing "**" — any depth (including none)
                    let after = pattern.index(after: next)
                    if after < pattern.endIndex, pattern[after] == "/" {
                        re += "(?:[^/]+/)*"
                        i = pattern.index(after: after)
                        continue
                    }
                    re += ".*"
                    i = after
                    continue
                }
                re += "[^/]*"
            } else if c == "?" {
                re += "[^/]"
            } else {
                re += NSRegularExpression.escapedPattern(for: String(c))
            }
            i = pattern.index(after: i)
        }
        re += "$"
        return try? NSRegularExpression(pattern: re)
    }
}
