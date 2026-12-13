import Foundation
import Darwin

// Keeping Shoebox light on memory and disk, however big the library.
//
// What runs here:
//   • MemoryGuard watches two things while the app runs:
//       - macOS memory-pressure warnings (the same signal that leads to "Your system has run out of
//         application memory"). On a warning, caches are emptied. On a critical warning, running jobs
//         are paused too.
//       - Shoebox's own memory use. If a job pushes it past a safe ceiling, the job is paused and you're
//         told why, instead of the Mac grinding to a halt.
//   • PreviewCache keeps the folder of photos and videos fetched from the iPhone for Quick Look under a
//     size cap, deleting the least recently used first.
//
// Other rules, applied where the work happens:
//   • Long loops release memory per item (autoreleasepool): hashing per 4 MB chunk, Organize per file.
//   • Big sequential reads (hashing) bypass the file cache (F_NOCACHE), so checking 100 GB doesn't push
//     other apps out of memory.
//   • Reading from the drive uses a few threads at most: spinning disks slow down with parallel reads.
//   • Thumbnail caches are NSCaches with byte limits; macOS can also empty them when memory is short.

enum MemoryInfo {
    /// What Activity Monitor shows as this app's "Memory" (physical footprint), in bytes.
    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// The most Shoebox should ever need: a quarter of the Mac's memory, between 1.5 GB and 4 GB.
    static var ceiling: UInt64 {
        let quarter = ProcessInfo.processInfo.physicalMemory / 4
        return min(max(quarter, 1_500_000_000), 4_000_000_000)
    }
}

final class MemoryGuard {
    enum Event { case pressureWarning, pressureCritical, overCeiling(UInt64) }

    private var source: DispatchSourceMemoryPressure?
    private var timer: Timer?
    private let onEvent: (Event) -> Void
    private var lastOverCeiling = Date.distantPast

    init(onEvent: @escaping (Event) -> Void) {
        self.onEvent = onEvent
        let s = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        s.setEventHandler { [weak self] in
            guard let self else { return }
            self.onEvent(s.data.contains(.critical) ? .pressureCritical : .pressureWarning)
        }
        s.resume()
        source = s
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.check() }
    }

    deinit { source?.cancel(); timer?.invalidate() }

    private func check() {
        let used = MemoryInfo.footprint()
        guard used > MemoryInfo.ceiling, Date().timeIntervalSince(lastOverCeiling) > 60 else { return }
        lastOverCeiling = Date()
        onEvent(.overCeiling(used))
    }
}

enum PreviewCache {
    static let maxBytes: Int64 = 2_000_000_000

    static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Shoebox/Preview", isDirectory: true)
    }

    /// Deletes the least recently used previews until the folder is under `maxBytes`.
    static func trim(_ dir: URL = folder, maxBytes: Int64 = maxBytes, fm: FileManager = .default) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey, .isRegularFileKey]
        guard let e = fm.enumerator(at: dir, includingPropertiesForKeys: keys) else { return }
        var files: [(url: URL, size: Int64, used: Date)] = []
        for case let u as URL in e {
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            files.append((u, Int64(v.fileSize ?? 0), v.contentAccessDate ?? v.contentModificationDate ?? .distantPast))
        }
        var total = files.reduce(Int64(0)) { $0 + $1.size }
        for f in files.sorted(by: { $0.used < $1.used }) where total > maxBytes {
            try? fm.removeItem(at: f.url)
            total -= f.size
            let parent = f.url.deletingLastPathComponent()             // its per-item folder, only if now empty
            if parent.standardizedFileURL != dir.standardizedFileURL, (try? fm.contentsOfDirectory(atPath: parent.path))?.isEmpty == true {
                try? fm.removeItem(at: parent)
            }
        }
    }
}

/// Runs `body(i)` for every index using at most `workers` threads, taking indexes in order.
/// For disk-bound work: a few readers keep a drive busy, more just make it seek.
func boundedConcurrentForEach(_ count: Int, workers: Int, _ body: (Int) -> Void) {
    let lock = NSLock()
    var next = 0
    DispatchQueue.concurrentPerform(iterations: max(1, min(workers, count))) { _ in
        while true {
            lock.lock(); let i = next; next += 1; lock.unlock()
            guard i < count else { return }
            autoreleasepool { body(i) }
        }
    }
}
