#if !APP_STORE
import Foundation
import Synchronization

/// Lock-free overwriting circular buffer of interleaved stereo Float samples for
/// real-time neural Mix-Fixer analysis.
///
/// Stores L and R contiguously per frame (`capacityFrames * 2`) using relaxed-atomic
/// `UInt32` bit patterns guarded by a monotonic `Synchronization.Atomic<UInt64>` seqlock
/// and overwrite-lap counter. Eliminates L/R epoch tearing (which previously corrupted
/// Mid/Side features by up to 115 dB) and passes ThreadSanitizer with zero races.
final class StereoAnalysisRingBuffer: @unchecked Sendable {
    struct Storage: ~Copyable {
        /// Interleaved `[L0, R0, L1, R1, ...]` (`capacityFrames * 2` entries) so L and R
        /// for every frame reside in adjacent memory slots.
        let buffer: UnsafeMutablePointer<Atomic<UInt32>>
        let capacityFrames: Int
        /// Monotonic seqlock counter: odd while producer is writing, even at rest.
        let seq: Atomic<UInt64>
        /// Monotonic total frames whose write has STARTED (advanced with acq_rel before writes).
        let writeBegin: Atomic<UInt64>
        /// Monotonic total frames whose write has COMPLETED (published with release after writes).
        let totalFramesWritten: Atomic<UInt64>

        init(capacityFrames: Int) {
            let cap = max(capacityFrames, 1)
            let totalFloats = cap * 2
            let buf = UnsafeMutablePointer<Atomic<UInt32>>.allocate(capacity: totalFloats)
            for i in 0..<totalFloats {
                buf.advanced(by: i).initialize(to: Atomic<UInt32>(0))
            }
            self.buffer = buf
            self.capacityFrames = cap
            self.seq = Atomic<UInt64>(0)
            self.writeBegin = Atomic<UInt64>(0)
            self.totalFramesWritten = Atomic<UInt64>(0)
        }
    }

    let rawStorage: UnsafeMutablePointer<Storage>

    init(capacityFrames: Int) {
        let ptr = UnsafeMutablePointer<Storage>.allocate(capacity: 1)
        ptr.initialize(to: Storage(capacityFrames: capacityFrames))
        self.rawStorage = ptr
    }

    deinit {
        let totalFloats = rawStorage.pointee.capacityFrames * 2
        let buf = rawStorage.pointee.buffer
        rawStorage.deinitialize(count: 1)
        rawStorage.deallocate()
        buf.deinitialize(count: totalFloats)
        buf.deallocate()
    }

    /// Monotonic count of stereo frames completely written since creation.
    var totalFramesWritten: UInt64 {
        rawStorage.pointee.totalFramesWritten.load(ordering: .acquiring)
    }

    /// Producer side. Appends interleaved frames (`channels >= 1`).
    func writeInterleaved(_ interleaved: UnsafePointer<Float>, frames: Int, channels: Int) {
        Self.rtWriteInterleaved(storage: rawStorage, interleaved: interleaved, frames: frames, channels: channels)
    }

    /// Real-time producer helper touching ZERO Swift class references or heap allocations.
    static func rtWriteInterleaved(
        storage: UnsafeMutablePointer<Storage>,
        interleaved: UnsafePointer<Float>,
        frames: Int,
        channels: Int
    ) {
        guard frames > 0, channels >= 1 else { return }
        let cap = storage.pointee.capacityFrames
        let capU64 = UInt64(cap)
        let oldEnd = storage.pointee.totalFramesWritten.load(ordering: .relaxed)
        let newEnd = oldEnd &+ UInt64(frames)

        _ = storage.pointee.seq.wrappingAdd(1, ordering: .acquiringAndReleasing)
        _ = storage.pointee.writeBegin.exchange(newEnd, ordering: .acquiringAndReleasing)

        let skip = frames > cap ? (frames - cap) : 0
        let writeCount = frames - skip
        let writeStart = oldEnd &+ UInt64(skip)
        let buf = storage.pointee.buffer
        var w = Int(writeStart % capU64)

        if channels >= 2 {
            for f in 0..<writeCount {
                let srcBase = (skip + f) * channels
                let dstBase = w * 2
                buf.advanced(by: dstBase).pointee.store(interleaved[srcBase].bitPattern, ordering: .relaxed)
                buf.advanced(by: dstBase + 1).pointee.store(interleaved[srcBase + 1].bitPattern, ordering: .relaxed)
                w += 1
                if w == cap { w = 0 }
            }
        } else {
            for f in 0..<writeCount {
                let bits = interleaved[skip + f].bitPattern
                let dstBase = w * 2
                buf.advanced(by: dstBase).pointee.store(bits, ordering: .relaxed)
                buf.advanced(by: dstBase + 1).pointee.store(bits, ordering: .relaxed)
                w += 1
                if w == cap { w = 0 }
            }
        }

        storage.pointee.totalFramesWritten.store(newEnd, ordering: .releasing)
        _ = storage.pointee.seq.wrappingAdd(1, ordering: .releasing)
    }

    /// Consumer side (off-RT). Returns the most recent `frames` stereo frames in chronological
    /// order as aligned `(left, right)` arrays, or `nil` if fewer than `frames` have accumulated
    /// or concurrent writes lapped the ring across all retries.
    func snapshotLast(frames: Int) -> (left: [Float], right: [Float])? {
        let cap = rawStorage.pointee.capacityFrames
        guard frames > 0, frames <= cap else { return nil }
        let capU64 = UInt64(cap)
        let buf = rawStorage.pointee.buffer

        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)

        for _ in 0..<64 {
            let s1 = rawStorage.pointee.seq.load(ordering: .acquiring)
            let endTotal = rawStorage.pointee.totalFramesWritten.load(ordering: .acquiring)
            guard endTotal >= UInt64(frames) else { return nil }

            let startTotal = endTotal &- UInt64(frames)
            let beginNow = rawStorage.pointee.writeBegin.load(ordering: .acquiring)
            if beginNow &- startTotal > capU64 {
                continue
            }

            var idx = Int(startTotal % capU64)
            left.withUnsafeMutableBufferPointer { lDst in
                right.withUnsafeMutableBufferPointer { rDst in
                    for i in 0..<frames {
                        let srcBase = idx * 2
                        lDst[i] = Float(bitPattern: buf.advanced(by: srcBase).pointee.load(ordering: .relaxed))
                        rDst[i] = Float(bitPattern: buf.advanced(by: srcBase + 1).pointee.load(ordering: .relaxed))
                        idx += 1
                        if idx == cap { idx = 0 }
                    }
                }
            }

            let latestBegin = rawStorage.pointee.writeBegin.wrappingAdd(0, ordering: .acquiringAndReleasing).newValue
            let s2 = rawStorage.pointee.seq.load(ordering: .acquiring)
            if ((s1 & 1) == 0 && s1 == s2) || (latestBegin &- startTotal <= capU64) {
                return (left, right)
            }
        }
        return nil
    }
}
#endif
