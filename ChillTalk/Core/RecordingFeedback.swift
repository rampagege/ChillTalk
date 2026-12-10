import AVFoundation
import Foundation

/// What the user hears around a recording: a rising chime when it starts, after which the
/// rest of the Mac goes quiet; when it ends the sound comes back and a falling chime plays.
/// Both are settings (`playsSoundCues`, `mutesOtherAudio`), on by default.
final class RecordingFeedback {
    private let muter = OutputMuter()
    private lazy var startChime = Chime(notes: [784, 1047])  // G5 → C6
    private lazy var stopChime = Chime(notes: [1047, 784])
    private var muteWork: DispatchWorkItem?
    private var isRecording = false
    /// Called when the start chime plays, with how long the microphone should ignore it.
    var onStartChime: ((TimeInterval) -> Void)?

    /// Undoes a mute left behind by a crash.
    func appDidLaunch() {
        muter.restoreLeftover()
    }

    /// Call on every recording-state change; acts when recording starts or ends.
    func update(isRecording recording: Bool) {
        guard recording != isRecording else { return }
        isRecording = recording
        let settings = SettingsManager.shared
        if recording {
            let chime = settings.playsSoundCues()
            if chime {
                startChime.play()
                onStartChime?(Chime.inputSilence)
            }
            guard settings.mutesOtherAudio() else { return }
            // Muting the output would cut the chime off, so let it ring out first.
            let work = DispatchWorkItem { [weak self] in self?.muter.mute() }
            muteWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (chime ? Chime.audibleLength : 0), execute: work)
        } else {
            muteWork?.cancel()
            muteWork = nil
            muter.restore()
            if settings.playsSoundCues() { stopChime.play() }
        }
    }

    /// Gives the sound back if the app quits mid-recording.
    func appWillTerminate() {
        muteWork?.cancel()
        muter.restore()
    }
}

/// A short two-note chime, synthesized so there's no sound file to ship.
private final class Chime {
    /// How long until the chime has faded enough to mute the output over it.
    static let audibleLength: TimeInterval = 0.18
    /// How much of the recording to blank out: the chime plus the speaker's latency and the
    /// room's echo.
    static let inputSilence: TimeInterval = 0.3
    private static let sampleRate = 44_100.0
    private static let noteSpacing = 0.06
    private static let noteLength = 0.2
    private static let decay = 0.035

    private let player: AVAudioPlayer?

    init(notes: [Double]) {
        player = try? AVAudioPlayer(data: Self.wav(notes: notes))
        player?.volume = 0.6
        player?.prepareToPlay()
    }

    func play() {
        guard let player = player else { return }
        player.stop()
        player.currentTime = 0
        player.play()
    }

    /// Each note: a sine with a little of its octave, a 4 ms attack and a quick decay, like a
    /// soft bell. Notes start `noteSpacing` apart and overlap.
    private static func wav(notes: [Double]) -> Data {
        let total = Int((noteSpacing * Double(notes.count - 1) + noteLength) * sampleRate)
        var samples = [Double](repeating: 0, count: total)
        for (index, frequency) in notes.enumerated() {
            let start = Int(Double(index) * noteSpacing * sampleRate)
            for n in 0..<Int(noteLength * sampleRate) where start + n < total {
                let t = Double(n) / sampleRate
                let envelope = min(1, t / 0.004) * exp(-t / decay)
                let tone = sin(2 * .pi * frequency * t) + 0.25 * sin(4 * .pi * frequency * t)
                samples[start + n] += 0.45 * envelope * tone
            }
        }
        let pcm = samples.map { Int16(max(-1, min(1, $0)) * Double(Int16.max)) }

        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        let byteCount = UInt32(pcm.count * 2)
        data.append(contentsOf: Array("RIFF".utf8))
        append(36 + byteCount)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))                       // fmt chunk size
        append(UInt16(1))                        // PCM
        append(UInt16(1))                        // mono
        append(UInt32(sampleRate))
        append(UInt32(sampleRate) * 2)           // bytes per second
        append(UInt16(2))                        // bytes per frame
        append(UInt16(16))                       // bits per sample
        data.append(contentsOf: Array("data".utf8))
        append(byteCount)
        pcm.forEach { append($0) }
        return data
    }
}
