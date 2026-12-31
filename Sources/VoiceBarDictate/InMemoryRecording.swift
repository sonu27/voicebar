import AudioToolbox
import AVFoundation

/// RecordingSink serializes writes. AudioToolbox can seek back to fill in the M4A header on close.
final class InMemoryRecording {
    let processingFormat: AVAudioFormat
    private let bytes = NSMutableData()
    private var file: AudioFileID?
    private var encoder: ExtAudioFileRef?

    init() throws {
        guard let pcm = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else {
            throw EncodingError()
        }
        processingFormat = pcm
        var aac = AudioStreamBasicDescription()
        aac.mFormatID = kAudioFormatMPEG4AAC
        aac.mSampleRate = processingFormat.sampleRate
        aac.mChannelsPerFrame = processingFormat.channelCount
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &size, &aac))

        try check(AudioFileInitializeWithCallbacks(
            Unmanaged.passUnretained(bytes).toOpaque(),
            { context, position, count, buffer, actual in
                let data = storage(context)
                guard position >= 0 else { return kAudioFilePositionError }
                let length = min(Int(count), max(0, data.length - Int(position)))
                if length > 0 { buffer.copyMemory(from: data.bytes + Int(position), byteCount: length) }
                actual.pointee = UInt32(length)
                return noErr
            },
            { context, position, count, buffer, actual in
                let data = storage(context)
                guard position >= 0, position <= Int.max - Int(count) else { return kAudioFilePositionError }
                let end = Int(position) + Int(count)
                if data.length < end { data.length = end }
                (data.mutableBytes + Int(position)).copyMemory(from: buffer, byteCount: Int(count))
                actual.pointee = count
                return noErr
            },
            { Int64(storage($0).length) },
            { context, length in
                guard length >= 0 else { return kAudioFilePositionError }
                storage(context).length = Int(length)
                return noErr
            },
            kAudioFileM4AType, &aac, [], &file
        ))
        guard let file else { throw EncodingError() }
        try check(ExtAudioFileWrapAudioFileID(file, true, &encoder))
        guard let encoder else { throw EncodingError() }
        try check(ExtAudioFileSetProperty(
            encoder, kExtAudioFileProperty_ClientDataFormat, size, processingFormat.streamDescription
        ))

        // Match the previous high-quality AAC setting and let the wrapper refresh its codec configuration.
        var converter: AudioConverterRef?
        var converterSize = UInt32(MemoryLayout.size(ofValue: converter))
        try check(ExtAudioFileGetProperty(encoder, kExtAudioFileProperty_AudioConverter, &converterSize, &converter))
        guard let converter else { throw EncodingError() }
        var quality = kAudioConverterQuality_High
        try check(AudioConverterSetProperty(converter, kAudioConverterCodecQuality, UInt32(MemoryLayout<UInt32>.size), &quality))
        var config: Unmanaged<CFArray>?
        try check(ExtAudioFileSetProperty(
            encoder, kExtAudioFileProperty_ConverterConfig, UInt32(MemoryLayout.size(ofValue: config)), &config
        ))
    }

    deinit { try? close() }

    func write(from buffer: AVAudioPCMBuffer) throws {
        guard let encoder, buffer.format == processingFormat else { throw EncodingError() }
        try check(ExtAudioFileWrite(encoder, buffer.frameLength, buffer.audioBufferList))
    }

    func finish() throws -> Data {
        try close()
        return bytes as Data
    }

    private func close() throws {
        // The wrapped AudioFileID belongs to us even after the encoder flushes its last packet.
        let flush = encoder.map(ExtAudioFileDispose) ?? noErr
        let finalize = file.map(AudioFileClose) ?? noErr
        encoder = nil
        file = nil
        try check(flush)
        try check(finalize)
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw EncodingError(status: status) }
    }

    private struct EncodingError: LocalizedError {
        var status: OSStatus = kAudioFileUnspecifiedError
        var errorDescription: String? { "Could not encode the recording (OSStatus \(status)). Try recording again." }
    }
}

private func storage(_ context: UnsafeMutableRawPointer) -> NSMutableData {
    Unmanaged<NSMutableData>.fromOpaque(context).takeUnretainedValue()
}
