import Foundation
import Synchronization

/// Lock-free overwriting circular buffer of mono Float samples for genre & spectrum analysis.
/// Producer (Core Audio IOProc thread) appends mono samples wait-free with zero allocations
/// and zero Swift ARC traffic via `rtWrite(storage:src:count:)`; consumer peeks the latest
/// chronological window off-thread with an atomic seqlock + lap detector that guarantees
/// tear-free snapshots and zero ThreadSanitizer races.
final class AnalysisRingBuffer: @unchecked Sendable {
    struct Storage: ~Copyable {
        /// Relaxed-atomic Float32 bit patterns so concurrent speculative reads under a
        /// seqlock retry loop are strictly race-free under C11/Swift memory model & TSan
        /// while compiling to plain `ldr`/`str` instructions on ARM64.
        let buffer: UnsafeMutablePointer<Atomic<UInt32>>
        let capacity: Int
        /// Monotonic seqlock counter: odd while a producer write is in progress, even at rest.
        let seq: Atomic<UInt64>
        /// Monotonic total samples whose write has STARTED (advanced with acq_rel before writes).
        let writeBegin: Atomic<UInt64>
        /// Monotonic total samples whose write has COMPLETED (published with release after writes).
        let totalSamplesWritten: Atomic<UInt64>

        init(capacity: Int) {
            let cap = max(capacity, 1)
            let buf = UnsafeMutablePointer<Atomic<UInt32>>.allocate(capacity: cap)
            for i in 0..<cap {
                buf.advanced(by: i).initialize(to: Atomic<UInt32>(0))
            }
            self.buffer = buf
            self.capacity = cap
            self.seq = Atomic<UInt64>(0)
            self.writeBegin = Atomic<UInt64>(0)
            self.totalSamplesWritten = Atomic<UInt64>(0)
        }
    }

    let rawStorage: UnsafeMutablePointer<Storage>

    init(capacity: Int) {
        let ptr = UnsafeMutablePointer<Storage>.allocate(capacity: 1)
        ptr.initialize(to: Storage(capacity: capacity))
        self.rawStorage = ptr
    }

    deinit {
        let cap = rawStorage.pointee.capacity
        let buf = rawStorage.pointee.buffer
        rawStorage.deinitialize(count: 1)
        rawStorage.deallocate()
        buf.deinitialize(count: cap)
        buf.deallocate()
    }

    /// Monotonic count of mono samples completely written since creation.
    var totalSamplesWritten: UInt64 {
        rawStorage.pointee.totalSamplesWritten.load(ordering: .acquiring)
    }

    /// Producer side. Appends mono samples, overwriting oldest.
    func write(_ src: UnsafePointer<Float>, count: Int) {
        Self.rtWrite(storage: rawStorage, src: src, count: count)
    }

    /// Real-time producer helper touching ZERO Swift class references or heap allocations.
    static func rtWrite(
        storage: UnsafeMutablePointer<Storage>,
        src: UnsafePointer<Float>,
        count: Int
    ) {
        guard count > 0 else { return }
        let cap = storage.pointee.capacity
        let capU64 = UInt64(cap)
        let oldEnd = storage.pointee.totalSamplesWritten.load(ordering: .relaxed)
        let newEnd = oldEnd &+ UInt64(count)

        _ = storage.pointee.seq.wrappingAdd(1, ordering: .acquiringAndReleasing)
        _ = storage.pointee.writeBegin.exchange(newEnd, ordering: .acquiringAndReleasing)

        // If a single write exceeds capacity, only the trailing `cap` samples survive.
        let skip = count > cap ? (count - cap) : 0
        let writeCount = count - skip
        let writeStart = oldEnd &+ UInt64(skip)
        let buf = storage.pointee.buffer

        var w = Int(writeStart % capU64)
        let srcPtr = src.advanced(by: skip)
        for i in 0..<writeCount {
            buf.advanced(by: w).pointee.store(srcPtr[i].bitPattern, ordering: .relaxed)
            w += 1
            if w == cap { w = 0 }
        }

        storage.pointee.totalSamplesWritten.store(newEnd, ordering: .releasing)
        _ = storage.pointee.seq.wrappingAdd(1, ordering: .releasing)
    }

    /// Consumer side (off-RT). Returns the most recent `count` samples in chronological order,
    /// or fewer if fewer have accumulated so far. Returns `nil` if empty or if concurrent writes
    /// continuously lapped the ring across all retries.
    func snapshotLast(_ count: Int) -> [Float]? {
        guard count > 0 else { return nil }
        let cap = rawStorage.pointee.capacity
        let capU64 = UInt64(cap)
        let maxWant = min(count, cap)
        let buf = rawStorage.pointee.buffer

        var out: [Float] = []
        for _ in 0..<64 {
            let s1 = rawStorage.pointee.seq.load(ordering: .acquiring)
            let endTotal = rawStorage.pointee.totalSamplesWritten.load(ordering: .acquiring)
            guard endTotal > 0 else { return nil }

            let available = Int(min(UInt64(maxWant), endTotal))
            let startTotal = endTotal &- UInt64(available)
            let beginNow = rawStorage.pointee.writeBegin.load(ordering: .acquiring)
            if beginNow &- startTotal > capU64 {
                continue
            }

            if out.count != available {
                out = [Float](repeating: 0, count: available)
            }

            var idx = Int(startTotal % capU64)
            out.withUnsafeMutableBufferPointer { dst in
                for i in 0..<available {
                    dst[i] = Float(bitPattern: buf.advanced(by: idx).pointee.load(ordering: .relaxed))
                    idx += 1
                    if idx == cap { idx = 0 }
                }
            }

            // Acquire-release barrier on `writeBegin` guarantees all preceding relaxed loads
            // finished before checking whether the producer started overwriting `[startTotal, endTotal)`.
            let latestBegin = rawStorage.pointee.writeBegin.wrappingAdd(0, ordering: .acquiringAndReleasing).newValue
            let s2 = rawStorage.pointee.seq.load(ordering: .acquiring)
            if ((s1 & 1) == 0 && s1 == s2) || (latestBegin &- startTotal <= capU64) {
                return out
            }
        }
        return nil
    }
}
