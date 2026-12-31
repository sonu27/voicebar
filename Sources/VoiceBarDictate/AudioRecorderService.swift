import AVFoundation
import Foundation

/// Microphone permission and capture via `AVAudioEngine`.
/// OpenAI receives compressed M4A data. Apple and Gemini consume live buffers.
@MainActor
final class AudioRecorderService {
    /// Called when the input device changes or disappears mid-recording (the engine stops itself).
    var onInputInterrupted: (() -> Void)?

    private var engine: AVAudioEngine?
    private var sink: RecordingSink?
    private var configurationObserver: NSObjectProtocol?

    var microphoneAccess: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    /// The name of the default input device, e.g. "MacBook Pro Microphone".
    var defaultInputDeviceName: String? {
        AVCaptureDevice.default(for: .audio)?.localizedName
    }

    func requestPermission() async -> Bool {
        switch microphoneAccess {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    func startRecording(
        destination: RecordingSink.Destination, retryIf: () -> Bool
    ) async throws -> RecordingSink {
        let (engine, sink) = try await Self.withInputRetry(ifCurrent: retryIf) {
            guard self.engine == nil else { throw RecorderError.alreadyRecording }
            return try Self.startEngine(destination: destination)
        }

        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let engine = self.engine, !engine.isRunning else { return }
                self.onInputInterrupted?()
            }
        }

        self.engine = engine
        self.sink = sink
        return sink
    }

    /// After wake or an input change macOS can return a stale device. Retry once without
    /// blocking Escape, hold-to-talk release or the rest of the UI during the handover.
    static func withInputRetry<T>(ifCurrent: () -> Bool, start: () throws -> T) async throws -> T {
        do {
            return try start()
        } catch RecorderError.recordingFailed {
            try await Task.sleep(for: .milliseconds(200))
            guard ifCurrent() else { throw CancellationError() }
            return try start()
        }
    }

    private static func startEngine(
        destination: RecordingSink.Destination
    ) throws -> (AVAudioEngine, RecordingSink) {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw RecorderError.noInputDevice
        }

        let sink = try RecordingSink(inputFormat: inputFormat, destination: destination)
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat, block: sink.makeTapBlock())
        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw RecorderError.recordingFailed(error.localizedDescription)
        }
        return (engine, sink)
    }

    /// Finalize captured M4A data, or return nil for a live session.
    @discardableResult
    func stopRecording() throws -> Data? {
        guard let engine else {
            return nil
        }

        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        configurationObserver = nil

        self.engine = nil
        defer { self.sink = nil }
        return try sink?.finish()
    }

    func currentInputLevel() -> Double {
        sink?.currentLevel ?? 0
    }
}

/// Receives microphone buffers on the audio tap thread. `levelLock` protects the meter,
/// and `lock` guards all remaining mutable state and serializes conversion and delivery.
final class RecordingSink: @unchecked Sendable {
    typealias BufferHandler = @Sendable (AVAudioPCMBuffer) -> Void

    enum Destination { case m4a, live }

    static let minimumMeteringPower = -50.0

    let inputFormat: AVAudioFormat

    private let lock = NSLock()
    private var recording: InMemoryRecording?
    private let converter: PCMConverter?
    private var recordingError: Error?
    // Reading the meter must never wait for conversion or encoding.
    private let levelLock = NSLock()
    private var level = 0.0
    private var bufferHandler: BufferHandler?
    private var heldBuffers: [AVAudioPCMBuffer] = []

    init(inputFormat: AVAudioFormat, destination: Destination) throws {
        self.inputFormat = inputFormat
        switch destination {
        case .m4a:
            let recording = try InMemoryRecording()
            guard let converter = PCMConverter(from: inputFormat, to: recording.processingFormat) else {
                throw RecorderError.unsupportedInputFormat
            }
            self.recording = recording
            self.converter = converter
        case .live:
            converter = nil
        }
    }

    /// Built outside any actor so the tap closure is not main-actor isolated (it runs on an audio thread).
    func makeTapBlock() -> AVAudioNodeTapBlock {
        { [self] buffer, _ in
            process(buffer)
        }
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        let bufferLevel = Self.normalizedLevel(of: buffer)
        levelLock.withLock { level = bufferLevel }

        lock.lock()
        defer { lock.unlock() }

        if let converter {
            guard recordingError == nil, let recording, let converted = converter.convert(buffer) else { return }
            do {
                try recording.write(from: converted)
            } catch {
                recordingError = error
            }
        } else if let bufferHandler {
            bufferHandler(buffer)
        } else if let copy = buffer.deepCopy() {
            heldBuffers.append(copy)
        }
    }

    /// Delivers any held audio to `handler` in order, then streams new audio to it directly.
    func attachBufferHandler(_ handler: @escaping BufferHandler) {
        lock.lock()
        defer { lock.unlock() }

        for buffer in heldBuffers {
            handler(buffer)
        }
        heldBuffers.removeAll()
        bufferHandler = handler
    }

    func finish() throws -> Data? {
        try lock.withLock {
            guard let recording else { return nil }
            defer { self.recording = nil }
            if let recordingError { throw recordingError }
            return try recording.finish()
        }
    }

    var currentLevel: Double {
        levelLock.withLock { level }
    }

    /// RMS of the first channel mapped from -50...0 dBFS to 0...1.
    static func normalizedLevel(of buffer: AVAudioPCMBuffer) -> Double {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else {
            return 0
        }

        let frameCount = Int(buffer.frameLength)
        var sumOfSquares: Float = 0
        for index in 0..<frameCount {
            let sample = channel[index]
            sumOfSquares += sample * sample
        }
        let rms = sqrt(Double(sumOfSquares) / Double(frameCount))
        guard rms > 0 else { return 0 }

        let power = 20 * log10(rms)
        let clamped = max(minimumMeteringPower, min(0, power))
        return (clamped - minimumMeteringPower) / -minimumMeteringPower
    }
}

/// Streaming sample-rate / channel / sample-format conversion. Not thread-safe; callers serialize access.
final class PCMConverter: @unchecked Sendable {
    let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter?

    init?(from inputFormat: AVAudioFormat, to outputFormat: AVAudioFormat) {
        self.outputFormat = outputFormat
        if inputFormat == outputFormat {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                return nil
            }
            self.converter = converter
        }
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else {
            return buffer
        }

        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return nil
        }

        let input = ConverterInput(buffer: buffer)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if input.isConsumed {
                // `.noDataNow` keeps the converter's resampler state for the next buffer.
                inputStatus.pointee = .noDataNow
                return nil
            }
            input.isConsumed = true
            inputStatus.pointee = .haveData
            return input.buffer
        }

        guard status != .error, output.frameLength > 0 else {
            return nil
        }
        return output
    }
}

private final class ConverterInput: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    var isConsumed = false

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }
}

extension AVAudioPCMBuffer {
    /// Tap buffers may be reused by the engine, so anything kept past the callback is copied.
    func deepCopy() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else {
            return nil
        }
        copy.frameLength = frameLength

        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (sourceBuffer, destinationBuffer) in zip(source, destination) {
            guard let sourceData = sourceBuffer.mData, let destinationData = destinationBuffer.mData else {
                continue
            }
            memcpy(destinationData, sourceData, Int(min(sourceBuffer.mDataByteSize, destinationBuffer.mDataByteSize)))
        }
        return copy
    }
}

enum RecorderError: LocalizedError {
    case alreadyRecording
    case noInputDevice
    case unsupportedInputFormat
    case recordingFailed(String)

    var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            return "Recording has already started."
        case .noInputDevice:
            return "No microphone is available. Connect one or choose an input in System Settings > Sound."
        case .unsupportedInputFormat:
            return "The microphone's audio format is not supported."
        case .recordingFailed(let reason):
            return "The audio engine could not start: \(reason)"
        }
    }
}

/// Flags a recording that has heard nothing at all, which usually means the wrong input device or a muted mic.
/// Once any sound is heard it never fires again, so a quiet pause mid-sentence does not trigger it.
struct SilenceDetector {
    var threshold = 0.05
    var gracePeriod: TimeInterval = 4

    private(set) var startedAt: Date
    private(set) var hasHeardSound = false

    init(startedAt: Date = Date()) {
        self.startedAt = startedAt
    }

    /// Returns true while the "no audio" warning should show.
    mutating func update(level: Double, at date: Date = Date()) -> Bool {
        if level > threshold {
            hasHeardSound = true
        }
        return !hasHeardSound && date.timeIntervalSince(startedAt) >= gracePeriod
    }
}
