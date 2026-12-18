import Foundation

/// All times are seconds on the audio device's host clock. A buffer may
/// have been captured long before its tap callback runs.
struct MicCaptureGate {
    private(set) var localMuteIntent = false
    private(set) var attached = false
    private(set) var generation: UUID?
    private(set) var inputID = UUID()

    // Keep transitions since the last callback. We only ever accept the
    // newest open interval, so older intervals can then be discarded.
    private var cutoffs: [TimeInterval] = []
    private var lastCutoff: TimeInterval = 0

    mutating func setMuted(_ value: Bool, at time: TimeInterval) {
        guard localMuteIntent != value else { return }
        localMuteIntent = value
        transition(at: time)
    }

    mutating func setAttached(_ value: Bool, at time: TimeInterval) {
        guard attached != value else { return }
        attached = value
        transition(at: time)
    }

    mutating func replaceInput(at time: TimeInterval) {
        inputID = UUID()
        transition(at: time)
    }

    private mutating func transition(at time: TimeInterval) {
        cutoffs.append(max(cutoffs.last ?? lastCutoff, time))
        generation = attached && !localMuteIntent ? UUID() : nil
    }

    /// A closed gate drops even a valid prefix. After reopening, round up
    /// to the first sample at or beyond the most recent cutoff.
    mutating func allowedFrames(start: TimeInterval?, count: Int, sampleRate: Double) -> Range<Int>? {
        guard generation != nil, count > 0, sampleRate.isFinite, sampleRate > 0 else { return nil }
        let cutoff = cutoffs.last ?? lastCutoff
        let frames: Range<Int>?
        if let start {
            guard start.isFinite, start >= 0 else { return nil }
            let skip = (max(0, cutoff - start) * sampleRate).rounded(.up)
            // A delayed buffer wholly before the transition doesn't prove
            // that the next untimestamped callback is safe.
            guard skip < Double(count) else { return nil }
            frames = Int(skip)..<count
        } else {
            frames = cutoffs.isEmpty ? 0..<count : nil
        }
        if !cutoffs.isEmpty {
            lastCutoff = cutoff
            cutoffs.removeAll(keepingCapacity: true)
        }
        return frames
    }
}
