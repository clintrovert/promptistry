import Foundation
import CoreServices

/// FSEvents watcher over the tool roots. Debounces bursts, then invokes the
/// handler; a slow fallback timer catches anything FSEvents misses.
public final class Watcher {
    private var stream: FSEventStreamRef?
    private let queue: DispatchQueue
    private let debounce: TimeInterval
    private let onChange: () -> Void
    private var pending: DispatchWorkItem?
    private var fallback: DispatchSourceTimer?

    public init(paths: [String], queue: DispatchQueue, debounce: TimeInterval = 0.5,
                fallbackInterval: TimeInterval = 60, onChange: @escaping () -> Void) {
        self.queue = queue
        self.debounce = debounce
        self.onChange = onChange

        let existing = paths.filter { FileManager.default.fileExists(atPath: $0) }
        if !existing.isEmpty {
            var context = FSEventStreamContext()
            context.info = Unmanaged.passUnretained(self).toOpaque()
            let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
                guard let info else { return }
                let watcher = Unmanaged<Watcher>.fromOpaque(info).takeUnretainedValue()
                watcher.fire()
            }
            stream = FSEventStreamCreate(
                nil, callback, &context, existing as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.3,
                UInt32(kFSEventStreamCreateFlagNone))
            if let stream {
                FSEventStreamSetDispatchQueue(stream, queue)
                FSEventStreamStart(stream)
            }
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + fallbackInterval, repeating: fallbackInterval)
        timer.setEventHandler { [weak self] in self?.onChange() }
        timer.resume()
        fallback = timer
    }

    private func fire() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.onChange() }
        pending = work
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    public func stop() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        fallback?.cancel()
        fallback = nil
        pending?.cancel()
    }

    deinit { stop() }
}
