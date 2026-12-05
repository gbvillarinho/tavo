import CoreServices
import Foundation
import Synchronization

/// Reports that something changed inside a directory tree, or that the directory itself was moved or
/// deleted. Events are not otherwise interpreted: callers rescan, so a burst (a Git checkout) and a
/// single edit are handled the same way. Tavo's own writes are reported too; callers recognize them
/// by fingerprint. Events about the directory's own attributes (including its creation, which FSEvents
/// may deliver just after starting) are not changes to its contents and are ignored.
public final class DirectoryWatcher: Sendable {
    /// One element per batch of file-system events. Ends when the watcher is stopped.
    public let changes: AsyncStream<Void>
    private let stream: Mutex<FSEventStreamRef?>
    private let continuation: AsyncStream<Void>.Continuation

    public init?(directory: URL, latency: TimeInterval = 0.1) {
        let (changes, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        // realpath, not resolvingSymlinksInPath: FSEvents reports /private/var/…, which Foundation strips.
        let root = directory.withUnsafeFileSystemRepresentation { path in
            path.flatMap { realpath($0, nil) }.map { resolved in
                defer { free(resolved) }
                return String(cString: resolved)
            }
        } ?? directory.path
        let box = Unmanaged.passRetained(ContinuationBox(continuation, root: root))
        var context = FSEventStreamContext(
            version: 0, info: box.toOpaque(), retain: nil,
            release: { info in info.map { Unmanaged<ContinuationBox>.fromOpaque($0).release() } },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let box = Unmanaged<ContinuationBox>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(paths, to: NSArray.self)
            for i in 0..<count {
                let rootChanged = flags[i] & UInt32(kFSEventStreamEventFlagRootChanged) != 0
                if rootChanged || (paths[i] as? String) != box.root {
                    box.continuation.yield()
                    return
                }
            }
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, [root] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags
        ) else {
            box.release()
            return nil
        }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "dev.tavo.watcher", qos: .utility))
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.changes = changes
        self.continuation = continuation
        self.stream = Mutex(stream)
    }

    public func stop() {
        let stream = self.stream.withLock { stream in
            defer { stream = nil }
            return stream
        }
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        continuation.finish()
    }

    deinit { stop() }
}

private final class ContinuationBox: Sendable {
    let continuation: AsyncStream<Void>.Continuation
    let root: String
    init(_ continuation: AsyncStream<Void>.Continuation, root: String) {
        self.continuation = continuation
        self.root = root
    }
}
