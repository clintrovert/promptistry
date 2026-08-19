import Foundation

/// ~/.promptistry/config.json — user-editable.
public struct Config: Codable, Sendable {
    public struct ToolConfig: Codable, Sendable {
        /// Ingest cutoff: records older than this are skipped.
        /// Distant past = full backfill; "now" at setup = start fresh.
        /// nil = tool not yet configured (scan only from first-seen time).
        public var since: Date?
        public var enabled: Bool?
        public init(since: Date? = nil, enabled: Bool? = nil) {
            self.since = since; self.enabled = enabled
        }
        public var isEnabled: Bool { enabled ?? true }
    }

    public var tools: [String: ToolConfig]
    /// Glob patterns on project paths whose prompts are never indexed.
    public var denylist: [String]
    /// Extra redaction rules: name -> regex.
    public var redactionPatterns: [String: String]
    /// Palette hotkey, e.g. "cmd+shift+p".
    public var hotkey: String

    public init() {
        tools = [:]
        denylist = []
        redactionPatterns = [:]
        hotkey = "cmd+shift+p"
    }

    public static func load(from url: URL = PromptistryPaths.config) -> Config {
        guard let data = try? Data(contentsOf: url) else { return Config() }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode(Config.self, from: data)) ?? Config()
    }

    public func save(to url: URL = PromptistryPaths.config) throws {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try enc.encode(self).write(to: url, options: [.atomic])
    }

    /// Effective cutoff for a tool. Unconfigured tools capture from "now" on
    /// first sight (recorded in the store's meta) rather than backfilling silently.
    public func since(for toolID: String, firstSeenFallback: Date) -> Date {
        if let s = tools[toolID]?.since { return s }
        return firstSeenFallback
    }

    public func isDenied(project: String?) -> Bool {
        guard let project, !denylist.isEmpty else { return false }
        for pattern in denylist {
            if let re = Glob.compile(pattern),
               re.firstMatch(in: project, range: NSRange(project.startIndex..., in: project)) != nil {
                return true
            }
        }
        return false
    }
}

/// Single-writer lock so the app and CLI never both mutate the store.
public enum StoreLock {
    public static func acquire(url: URL = PromptistryPaths.lock) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        if fd >= 0 {
            let pid = "\(ProcessInfo.processInfo.processIdentifier)"
            _ = pid.withCString { write(fd, $0, strlen($0)) }
            close(fd)
            return
        }
        // Lock exists — stale?
        if let content = try? String(contentsOf: url, encoding: .utf8),
           let pid = Int32(content.trimmingCharacters(in: .whitespacesAndNewlines)) {
            if kill(pid, 0) == 0 {
                throw PromptistryError.locked(pid: pid)
            }
            // Stale: previous owner is gone.
            try? fm.removeItem(at: url)
            try acquire(url: url)
            return
        }
        try? fm.removeItem(at: url)
        try acquire(url: url)
    }

    public static func release(url: URL = PromptistryPaths.lock) {
        try? FileManager.default.removeItem(at: url)
    }
}
