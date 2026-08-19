import Foundation
import AppKit
import PromptistryKit

/// Owns the store, watcher, and ingest loop; serves search results to the UI.
/// All store access funnels through `queue`.
@MainActor
final class AppState: ObservableObject {
    @Published var results: [Prompt] = []
    @Published var query: String = "" { didSet { runSearch() } }
    @Published var toolFilter: String? = nil { didSet { runSearch() } }
    @Published var toolCounts: [(tool: String, count: Int)] = []
    @Published var selection: Int = 0
    @Published var statusText: String = ""

    private let queue = DispatchQueue(label: "com.promptistry.store")
    private var store: Store?
    private var watcher: Watcher?
    private var manifests: [ToolManifest] = []
    private var config = Config.load()
    private var flushPending = false

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            do {
                try StoreLock.acquire()
                let store = try Store(keyProvider: KeychainKeyProvider())
                let dir = try ManifestLoader.runtimeDirectory(seedFrom: Bundle.main.resourceURL?
                    .appendingPathComponent("Manifests"))
                let manifests = try ManifestLoader.load(from: dir)
                Task { @MainActor in
                    self.store = store
                    self.manifests = manifests
                    self.startWatching()
                    self.ingest()
                    self.runSearch()
                }
            } catch let e as PromptistryError {
                Task { @MainActor in
                    if case .locked(let pid) = e {
                        self.statusText = "store locked by pid \(pid) — quit the other instance"
                    } else {
                        self.statusText = "\(e)"
                    }
                }
            } catch {
                Task { @MainActor in self.statusText = "\(error)" }
            }
        }
    }

    private func startWatching() {
        let roots = manifests.compactMap { $0.resolveRoot()?.path }
        watcher = Watcher(paths: roots, queue: queue) { [weak self] in
            Task { @MainActor in self?.ingest() }
        }
    }

    func ingest() {
        guard let store else { return }
        let manifests = self.manifests
        var config = self.config
        queue.async { [weak self] in
            let engine = IngestEngine(store: store,
                                      redactor: Redactor(extraPatterns: config.redactionPatterns),
                                      isDenied: { config.isDenied(project: $0) })
            var newCount = 0
            for m in manifests where config.tools[m.id]?.isEnabled ?? true {
                if config.tools[m.id] == nil {
                    config.tools[m.id] = Config.ToolConfig(since: Date())
                    try? config.save()
                }
                let since = config.since(for: m.id, firstSeenFallback: Date.distantFuture)
                if let stats = try? engine.scan(m, since: since) {
                    newCount += stats.inserted
                }
            }
            self?.scheduleFlush()
            if newCount > 0 {
                Task { @MainActor in
                    self?.config = config
                    self?.runSearch()
                }
            }
        }
    }

    /// Debounced flush ~2s after the last write, amortizing re-encryption.
    private nonisolated func scheduleFlush() {
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            Task { @MainActor in
                guard let self, let store = self.store else { return }
                self.queue.async { try? store.flush() }
            }
        }
    }

    func runSearch() {
        guard let store else { return }
        let q = query, tool = toolFilter
        queue.async { [weak self] in
            let results = (try? store.search(q, tool: tool, limit: 60)) ?? []
            let counts = (try? store.tools()) ?? []
            Task { @MainActor in
                guard let self else { return }
                self.results = results
                self.toolCounts = counts
                self.selection = min(self.selection, max(0, results.count - 1))
            }
        }
    }

    func copySelected() {
        guard results.indices.contains(selection) else { return }
        let text = results[selection].text
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    func flushNow() {
        guard let store else { return }
        queue.sync { try? store.flush() }
    }

    func shutdown() {
        watcher?.stop()
        flushNow()
        StoreLock.release()
    }
}
