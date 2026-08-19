import Foundation

/// Declarative adapter for one agent CLI's on-disk prompt logs.
/// A tool is a data file, not code: adding an agent means adding a manifest.
public struct ToolManifest: Codable, Sendable {
    public var id: String
    public var name: String
    /// Candidate roots; `$VAR` and `~` are expanded, first existing directory wins.
    public var roots: [String]
    /// Adapter provenance: "verified" (tested against real logs) or
    /// "source-derived" (schema read from the tool's source; no real sample yet).
    public var status: String?
    public var sources: [Source]

    public struct Source: Codable, Sendable {
        /// File pattern relative to the root (jsonl/json formats).
        public var glob: String?
        /// "jsonl" (one record per line), "json" (whole-file document),
        /// "sqlite" (query a database via `path`/`glob` + `query`), or
        /// "lines" (plain-text files; `linePattern` captures the prompt).
        public var format: String
        /// For format "json": dotted path to the array of records ("" = document root).
        public var records: String?
        /// Required equality conditions, dotted path -> expected value(s).
        /// A record missing the key does not match (strict — protects against
        /// old formats leaking synthetic content through).
        public var match: [String: MatchValue]?
        /// Dotted path to prompt text: a string, or an array of parts
        /// (strings, or objects whose `type == "text"` carry a `text` field).
        /// Required for jsonl/json formats.
        public var text: String?
        /// sqlite format: database file relative to the root.
        public var path: String?
        /// sqlite format: read-only SELECT returning columns aliased
        /// `text` (required), and optionally `session`, `project`, `ts_ms`
        /// (unix millis) and `cursor` (monotonic id; defaults to ts_ms).
        /// Must contain one `?` placeholder bound to the incremental cursor
        /// (last seen value; 0 on first scan).
        public var query: String?
        /// lines format: regex applied per line; capture group 1 is the prompt.
        public var linePattern: String?
        public var timestamp: Timestamp?
        public var session: String?
        public var sessionFromPath: PathExtract?
        public var project: String?
        public var projectFromPath: PathExtract?
        /// Records matching any rule are dropped (synthetic/machine-authored text).
        public var exclude: [Exclude]?
    }

    public struct Timestamp: Codable, Sendable {
        public var path: String
        /// "iso8601" | "unixMillis" | "unixSeconds". Missing/invalid falls back to file mtime.
        public var format: String
    }

    public struct PathExtract: Codable, Sendable {
        /// Regex with one capture group, applied to the path relative to the root.
        public var regex: String?
        /// Component index into the relative path (negative counts from the end,
        /// -1 being the file name).
        public var component: Int?
        /// "urlencoded" to percent-decode the extracted value.
        public var decode: String?
    }

    public struct Exclude: Codable, Sendable {
        public var prefix: String?
        public var contains: String?
        public var regex: String?
    }

    /// String / [String] / Bool / Number — compared against the record loosely
    /// (both sides stringified), so `false` matches JSON `false`.
    public enum MatchValue: Codable, Sendable {
        case one(String)
        case many([String])
        case bool(Bool)
        case number(Double)

        public init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let b = try? c.decode(Bool.self) { self = .bool(b); return }
            if let n = try? c.decode(Double.self) { self = .number(n); return }
            if let s = try? c.decode(String.self) { self = .one(s); return }
            self = .many(try c.decode([String].self))
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .one(let s): try c.encode(s)
            case .many(let a): try c.encode(a)
            case .bool(let b): try c.encode(b)
            case .number(let n): try c.encode(n)
            }
        }

        func matches(_ value: Any?) -> Bool {
            guard let value else { return false }
            let s = Self.stringify(value)
            switch self {
            case .one(let v): return v == s
            case .many(let vs): return vs.contains(s)
            case .bool(let b): return (b ? "true" : "false") == s
            case .number(let n):
                if let d = Double(s) { return d == n }
                return false
            }
        }

        static func stringify(_ value: Any) -> String {
            switch value {
            case let b as Bool: return b ? "true" : "false"
            case let s as String: return s
            case let n as NSNumber:
                // NSNumber bridges bools too; CFBooleans handled above via `as Bool`.
                if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
                if n.doubleValue == n.doubleValue.rounded() && abs(n.doubleValue) < 1e15 {
                    return String(Int64(n.doubleValue))
                }
                return String(n.doubleValue)
            default: return String(describing: value)
            }
        }
    }

    /// First root that exists on disk, expanded. `override` wins when given (tests).
    /// Roots are canonicalized with POSIX realpath so relative-path math against
    /// enumerated files stays consistent — FileManager's enumerator returns
    /// /private/var/... paths while Foundation's resolvingSymlinksInPath
    /// deliberately leaves /var/folders unresolved.
    public func resolveRoot(override: String? = nil) -> URL? {
        if let override {
            let expanded = (override as NSString).expandingTildeInPath
            return URL(fileURLWithPath: Self.canonicalPath(expanded))
        }
        for r in roots {
            let expanded = Self.expandPath(r)
            guard !expanded.isEmpty else { continue }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: Self.canonicalPath(expanded))
            }
        }
        return nil
    }

    public static func canonicalPath(_ path: String) -> String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buf) != nil else { return path }
        return String(cString: buf)
    }

    public static func expandPath(_ path: String) -> String {
        var p = path
        if p.hasPrefix("$") {
            let name = String(p.dropFirst().prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
            guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else { return "" }
            p = value + p.dropFirst(1 + name.count)
        }
        return (p as NSString).expandingTildeInPath
    }
}

public enum ManifestLoader {
    /// Load every `*.json` manifest in a directory, sorted by id.
    public static func load(from dir: URL) throws -> [ToolManifest] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        var out: [ToolManifest] = []
        for f in files where f.pathExtension == "json" {
            let data = try Data(contentsOf: f)
            do {
                out.append(try JSONDecoder().decode(ToolManifest.self, from: data))
            } catch {
                throw NSError(domain: "Promptistry", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "manifest \(f.lastPathComponent): \(error.localizedDescription)"])
            }
        }
        return out.sorted { $0.id < $1.id }
    }

    /// Runtime manifest directory: ~/.promptistry/manifests, seeded from `seed` when empty.
    public static func runtimeDirectory(seedFrom seed: URL?) throws -> URL {
        let dir = PromptistryPaths.home.appendingPathComponent("manifests")
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let existing = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        if existing.filter({ $0.hasSuffix(".json") }).isEmpty, let seed,
           let seeds = try? fm.contentsOfDirectory(at: seed, includingPropertiesForKeys: nil) {
            for s in seeds where s.pathExtension == "json" {
                try? fm.copyItem(at: s, to: dir.appendingPathComponent(s.lastPathComponent))
            }
        }
        return dir
    }
}

public enum PromptistryPaths {
    public static var home: URL {
        if let env = ProcessInfo.processInfo.environment["PROMPTISTRY_HOME"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".promptistry")
    }
    public static var store: URL { home.appendingPathComponent("store.enc") }
    public static var config: URL { home.appendingPathComponent("config.json") }
    public static var lock: URL { home.appendingPathComponent("lock.pid") }
}
