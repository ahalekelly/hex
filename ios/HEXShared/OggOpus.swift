import Accelerate
import AVFAudio
import Foundation
import os

/// Encodes a recording as Ogg Opus (RFC 7845) with Apple's Opus encoder, the smallest upload
/// both cloud providers read: 24 kb/s mono at 16 kHz, a tenth of the PCM it replaces. Apple
/// writes Opus only into CAF, so the packets go into Ogg pages here. Fed as the capture
/// arrives, so a dictation's upload is ready when it stops.
nonisolated final class OggOpusEncoder {
    static let sampleRate = StreamingAudioResampler.targetSampleRate
    static let requestedBitRate = 24_000
    /// 20 ms packets, Opus's usual size for speech. Apple's encoder takes only whole packets.
    static let framesPerPacket: AVAudioFrameCount = 320
    /// Ogg granule positions count 48 kHz samples whatever the rate (RFC 7845 §4).
    private static let granuleScale: Int64 = 3

    /// The bit rate Apple's encoder settled on, which snaps the requested one to its own steps.
    let bitRate: Int
    private let encoder: AVAudioConverter
    private let pending: AVAudioPCMBuffer
    private let whole: AVAudioPCMBuffer
    private let packets: AVAudioCompressedBuffer
    private let writer = OggWriter()
    private let preSkip: Int64
    private var inputFrames: Int64 = 0
    private var encodedGranule: Int64 = 0

    init() throws {
        var description = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: Self.framesPerPacket, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0
        )
        guard let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate, channels: 1, interleaved: false),
              let opus = AVAudioFormat(streamDescription: &description),
              let encoder = AVAudioConverter(from: pcm, to: opus),
              let pending = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 1 << 16),
              let whole = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 1 << 16)
        else { throw CocoaError(.featureUnsupported) }
        encoder.bitRate = Self.requestedBitRate
        self.bitRate = encoder.bitRate
        self.encoder = encoder
        self.pending = pending
        self.whole = whole
        packets = AVAudioCompressedBuffer(format: opus, packetCapacity: 64, maximumPacketSize: max(encoder.maximumOutputPacketSize, 1_500))
        preSkip = Int64(encoder.primeInfo.leadingFrames) * Self.granuleScale
        writer.write(packet: Self.head(preSkip: UInt16(clamping: preSkip)), granule: 0, endsPage: true)
        writer.write(packet: Self.tags, granule: 0, endsPage: true)
    }

    func append(pcm16 samples: UnsafeBufferPointer<Int16>) throws {
        var scale: Float = 1.0 / 32_768
        var offset = 0
        while offset < samples.count {
            let start = Int(pending.frameLength)
            let count = min(samples.count - offset, Int(pending.frameCapacity) - start)
            let target = pending.floatChannelData![0] + start
            vDSP_vflt16(samples.baseAddress! + offset, 1, target, 1, vDSP_Length(count))
            vDSP_vsmul(target, 1, &scale, target, 1, vDSP_Length(count))
            pending.frameLength += AVAudioFrameCount(count)
            inputFrames += Int64(count)
            try encodeWholePackets(padding: false)
            offset += count
        }
    }

    /// Encodes what is left, padded to a whole packet, and returns the Ogg file.
    func finish() throws -> Data {
        guard inputFrames > 0 else { throw OggOpusError.noAudio }
        try encodeWholePackets(padding: true)
        try drain(endOfStream: true)
        // The last page's granule trims the padding and the encoder's tail (RFC 7845 §4.4).
        return writer.finish(granule: preSkip + inputFrames * Self.granuleScale)
    }

    /// Encodes a whole file, a chunk at a time.
    static func encode(_ input: URL) throws -> Data {
        let file = try AVAudioFile(forReading: input)
        guard let chunk = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384) else {
            throw CocoaError(.featureUnsupported)
        }
        let encoder = try OggOpusEncoder()
        guard let resampler = AVAudioConverter(from: file.processingFormat, to: encoder.pending.format) else {
            throw CocoaError(.featureUnsupported)
        }
        while file.framePosition < file.length {
            try file.read(into: chunk)
            guard chunk.frameLength > 0 else { throw OggOpusError.unreadableFrames }
            try encoder.resample(chunk, using: resampler)
            try encoder.encodeWholePackets(padding: false)
        }
        try encoder.resample(nil, using: resampler)
        return try encoder.finish()
    }

    /// Resamples `buffer` to 16 kHz onto the end of `pending`; nil flushes the resampler's tail.
    private func resample(_ buffer: AVAudioPCMBuffer?, using resampler: AVAudioConverter) throws {
        let start = Int(pending.frameLength)
        guard let room = AVAudioPCMBuffer(pcmFormat: pending.format, frameCapacity: pending.frameCapacity - pending.frameLength) else {
            throw OggOpusError.resamplerFull
        }
        var given = false
        var error: NSError?
        let status = resampler.convert(to: room, error: &error) { _, inputStatus in
            guard let buffer else {
                inputStatus.pointee = .endOfStream
                return nil
            }
            guard !given else {
                inputStatus.pointee = .noDataNow
                return nil
            }
            given = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error { throw error ?? CocoaError(.featureUnsupported) }
        let frames = Int(room.frameLength)
        memcpy(pending.floatChannelData![0] + start, room.floatChannelData![0], frames * MemoryLayout<Float>.size)
        pending.frameLength += AVAudioFrameCount(frames)
        inputFrames += Int64(frames)
    }

    /// Hands the encoder the whole packets in `pending` (all of it, zero-padded, with `padding`)
    /// and keeps the remainder for next time.
    private func encodeWholePackets(padding: Bool) throws {
        let size = Int(Self.framesPerPacket)
        let available = Int(pending.frameLength)
        let count = padding ? (available + size - 1) / size * size : available / size * size
        guard count > 0 else { return }
        let source = pending.floatChannelData![0]
        let target = whole.floatChannelData![0]
        let taken = min(count, available)
        memcpy(target, source, taken * MemoryLayout<Float>.size)
        if count > taken { memset(target + taken, 0, (count - taken) * MemoryLayout<Float>.size) }
        whole.frameLength = AVAudioFrameCount(count)
        memmove(source, source + taken, (available - taken) * MemoryLayout<Float>.size)
        pending.frameLength = AVAudioFrameCount(available - taken)
        try drain(endOfStream: false)
    }

    /// Runs the encoder over `whole` (or, at the end, its lookahead) and pages every packet.
    private func drain(endOfStream: Bool) throws {
        var given = endOfStream
        let whole = self.whole
        while true {
            var error: NSError?
            let status = encoder.convert(to: packets, error: &error) { _, inputStatus in
                guard !given else {
                    inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                    return nil
                }
                given = true
                inputStatus.pointee = .haveData
                return whole
            }
            if status == .error { throw error ?? CocoaError(.featureUnsupported) }
            let bytes = packets.data.assumingMemoryBound(to: UInt8.self)
            for index in 0..<Int(packets.packetCount) {
                guard let packet = packets.packetDescriptions?[index] else { continue }
                let frames = packet.mVariableFramesInPacket > 0 ? packet.mVariableFramesInPacket : Self.framesPerPacket
                // Every packet's samples count, the pre-skip's priming included (RFC 7845 §4).
                encodedGranule += Int64(frames) * Self.granuleScale
                let data = Data(bytes: bytes + Int(packet.mStartOffset), count: Int(packet.mDataByteSize))
                writer.write(packet: data, granule: encodedGranule, endsPage: false)
            }
            if status == .endOfStream || status == .inputRanDry { return }
        }
    }

    /// The identification header (RFC 7845 §5.1): version 1, mono, 16 kHz input, no gain.
    static func head(preSkip: UInt16) -> Data {
        var data = Data("OpusHead".utf8)
        data.append(contentsOf: [1, 1])
        data.append(contentsOf: OggWriter.littleEndian(preSkip))
        data.append(contentsOf: OggWriter.littleEndian(UInt32(sampleRate)))
        data.append(contentsOf: [0, 0, 0])
        return data
    }

    /// The comment header (RFC 7845 §5.2): a vendor string and no comments.
    static var tags: Data {
        let vendor = Data("Hex".utf8)
        var data = Data("OpusTags".utf8)
        data.append(contentsOf: OggWriter.littleEndian(UInt32(vendor.count)))
        data.append(vendor)
        data.append(contentsOf: OggWriter.littleEndian(UInt32(0)))
        return data
    }
}

nonisolated enum OggOpusError: NoSpeechError, Equatable {
    /// The recording ended before a single packet: nothing was said.
    case noAudio
    /// The file says it has more frames than it gives.
    case unreadableFrames
    /// More resampled audio than `pending` holds, from one oversized buffer.
    case resamplerFull

    var meansNoSpeech: Bool { self == .noAudio }
}

/// The last in-keyboard recording's Ogg Opus, encoded while it recorded, until its
/// transcription takes it (`CloudTranscription`). One at most: every recording that closes
/// replaces it, with nil when its encoder failed, so an earlier recording's audio never
/// stands in for it.
nonisolated enum RecordingUploads {
    private static let stored = OSAllocatedUnfairLock<(url: URL, ogg: Data)?>(initialState: nil)

    static func store(_ ogg: Data?, for recording: URL) {
        stored.withLock { $0 = ogg.map { (recording, $0) } }
    }

    static func take(for recording: URL) -> Data? {
        stored.withLock { entry in
            guard let found = entry, found.url == recording else { return nil }
            entry = nil
            return found.ogg
        }
    }
}

/// Builds Ogg pages (RFC 3533) for one logical stream, several packets to a page.
nonisolated final class OggWriter {
    private let serial = UInt32.random(in: 0...UInt32.max)
    private var output = Data()
    private var sequence: UInt32 = 0
    private var segments: [UInt8] = []
    private var body = Data()
    private var granule: Int64 = 0
    /// The last finished page, held back so the end can mark it.
    private var lastPage: Data?

    /// Adds a packet ending at `granule`; `endsPage` gives it a page of its own (the headers).
    func write(packet: Data, granule: Int64, endsPage: Bool) {
        let lacing = [UInt8](repeating: 255, count: packet.count / 255) + [UInt8(packet.count % 255)]
        if segments.count + lacing.count > 255 || body.count > 4_000 { flush() }
        segments += lacing
        body.append(packet)
        self.granule = granule
        if endsPage { flush() }
    }

    /// The stream, its last page flagged end-of-stream at `granule`.
    func finish(granule end: Int64) -> Data {
        flush()
        guard var final = lastPage else { return output }
        final.replaceSubrange(6..<14, with: Self.littleEndian(UInt64(bitPattern: end)))
        final[5] |= 0x04
        Self.stampChecksum(&final)
        output.append(final)
        lastPage = nil
        return output
    }

    private func flush() {
        guard !segments.isEmpty else { return }
        if let lastPage { output.append(lastPage) }
        var page = Data("OggS".utf8)
        page.append(0)
        page.append(sequence == 0 ? 0x02 : 0)
        page.append(contentsOf: Self.littleEndian(UInt64(bitPattern: granule)))
        page.append(contentsOf: Self.littleEndian(serial))
        page.append(contentsOf: Self.littleEndian(sequence))
        page.append(contentsOf: Self.littleEndian(UInt32(0)))
        page.append(UInt8(segments.count))
        page.append(contentsOf: segments)
        page.append(body)
        Self.stampChecksum(&page)
        lastPage = page
        sequence += 1
        segments = []
        body = Data()
    }

    static func littleEndian<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    /// Ogg's CRC-32 (polynomial 0x04C11DB7, unreflected) over the page with its checksum zeroed.
    static func stampChecksum(_ page: inout Data) {
        page.replaceSubrange(22..<26, with: [0, 0, 0, 0])
        page.replaceSubrange(22..<26, with: littleEndian(checksum(page)))
    }

    static func checksum(_ bytes: Data) -> UInt32 {
        bytes.reduce(UInt32(0)) { crc, byte in (crc << 8) ^ table[Int(((crc >> 24) ^ UInt32(byte)) & 0xFF)] }
    }

    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index) << 24
        for _ in 0..<8 {
            value = value & 0x8000_0000 != 0 ? (value << 1) ^ 0x04C1_1DB7 : value << 1
        }
        return value
    }
}
