import Foundation
import Synchronization

/// Single-producer / single-consumer interleaved Float32 ring buffer.
/// Producer = Core Audio IOProc thread; Consumer = AVAudioEngine render thread.
///
/// Lock-free and RT-safe via `Synchronization.Atomic<UInt64>` monotonic non-wrapping
/// `writePos` and `readPos` counters with power-of-2 frame capacity and overrun protection
/// (never overwrites unread frames and never suffers `full == empty` ambiguity).
///
/// All RT state lives in a heap-allocated `Storage` struct (`rawStorage`) so Core Audio
/// callbacks touch ONLY raw C pointers with zero Swift ARC retain/release traffic.
final class AudioRingBuffer: @unchecked Sendable {
    struct Storage: ~Copyable {
        let buffer: UnsafeMutablePointer<Float>
        let capacity: Int
        let channels: Int
        let isPowerOfTwo: Bool
        let capacityMask: UInt64
        let writePos: Atomic<UInt64>
        let readPos: Atomic<UInt64>

        init(capacityFrames: Int, channels: Int) {
            let ch = max(1, channels)
            let capFrames = AudioRingBuffer.nextPowerOfTwo(max(1, capacityFrames))
            let capSamples = capFrames * ch
            let pow2 = (capSamples & (capSamples - 1)) == 0
            let buf = UnsafeMutablePointer<Float>.allocate(capacity: capSamples)
            buf.initialize(repeating: 0, count: capSamples)
            self.buffer = buf
            self.capacity = capSamples
            self.channels = ch
            self.isPowerOfTwo = pow2
            self.capacityMask = pow2 ? UInt64(capSamples - 1) : 0
            self.writePos = Atomic<UInt64>(0)
            self.readPos = Atomic<UInt64>(0)
        }
    }

    let rawStorage: UnsafeMutablePointer<Storage>

    init(capacityFrames: Int, channels: Int) {
        let ptr = UnsafeMutablePointer<Storage>.allocate(capacity: 1)
        ptr.initialize(to: Storage(capacityFrames: capacityFrames, channels: channels))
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

    private static func nextPowerOfTwo(_ n: Int) -> Int {
        let clamped = max(1, n)
        var v = 1
        while v < clamped && v < (Int.max >> 1) {
            v <<= 1
        }
        return v
    }

    /// Number of interleaved Float samples currently available to read.
    var available: Int {
        let w = rawStorage.pointee.writePos.load(ordering: .acquiring)
        let r = rawStorage.pointee.readPos.load(ordering: .acquiring)
        let diff = w &- r
        let cap = UInt64(rawStorage.pointee.capacity)
        return Int(min(diff, cap))
    }

    /// Producer side. `src` is interleaved Float samples.
    func write(_ src: UnsafePointer<Float>, count: Int) {
        Self.rtWrite(storage: rawStorage, src: src, count: count)
    }

    /// Consumer side. Reads up to `count` interleaved Float samples; returns actual count read.
    func read(_ dst: UnsafeMutablePointer<Float>, count: Int) -> Int {
        Self.rtRead(storage: rawStorage, dst: dst, count: count)
    }

    /// Real-time producer helper touching ZERO Swift class references or heap allocations.
    /// Drops incoming overflow frames cleanly (aligned to channel count) rather than
    /// overwriting unread samples or creating `full == empty` ambiguity.
    static func rtWrite(
        storage: UnsafeMutablePointer<Storage>,
        src: UnsafePointer<Float>,
        count: Int
    ) {
        guard count > 0 else { return }
        let cap = storage.pointee.capacity
        let capU64 = UInt64(cap)
        let r = storage.pointee.readPos.load(ordering: .acquiring)
        let w = storage.pointee.writePos.load(ordering: .relaxed)
        let used = w &- r
        let free = used < capU64 ? (capU64 &- used) : 0
        guard free > 0 else { return }

        let rawToWrite = min(UInt64(count), free)
        let ch = UInt64(storage.pointee.channels)
        let toWrite = Int((rawToWrite / ch) * ch)
        guard toWrite > 0 else { return }

        let buf = storage.pointee.buffer
        let idx = storage.pointee.isPowerOfTwo
            ? Int(w & storage.pointee.capacityMask)
            : Int(w % capU64)
        let first = min(toWrite, cap - idx)
        buf.advanced(by: idx).update(from: src, count: first)
        let second = toWrite - first
        if second > 0 {
            buf.update(from: src.advanced(by: first), count: second)
        }

        storage.pointee.writePos.store(w &+ UInt64(toWrite), ordering: .releasing)
    }

    /// Real-time consumer helper touching ZERO Swift class references or heap allocations.
    /// Returns the actual number of interleaved Float samples read.
    static func rtRead(
        storage: UnsafeMutablePointer<Storage>,
        dst: UnsafeMutablePointer<Float>,
        count: Int
    ) -> Int {
        guard count > 0 else { return 0 }
        let cap = storage.pointee.capacity
        let capU64 = UInt64(cap)
        let w = storage.pointee.writePos.load(ordering: .acquiring)
        let r = storage.pointee.readPos.load(ordering: .relaxed)
        let avail = w &- r
        let toRead = Int(min(UInt64(count), min(avail, capU64)))
        guard toRead > 0 else { return 0 }

        let buf = storage.pointee.buffer
        let idx = storage.pointee.isPowerOfTwo
            ? Int(r & storage.pointee.capacityMask)
            : Int(r % capU64)
        let first = min(toRead, cap - idx)
        dst.update(from: buf.advanced(by: idx), count: first)
        let second = toRead - first
        if second > 0 {
            dst.advanced(by: first).update(from: buf, count: second)
        }

        storage.pointee.readPos.store(r &+ UInt64(toRead), ordering: .releasing)
        return toRead
    }
}
