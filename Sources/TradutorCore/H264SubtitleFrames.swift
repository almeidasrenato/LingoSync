import AVFoundation
import VideoToolbox

/// Lê H.264 com parâmetros SPS/PPS novos dentro da faixa, quando o
/// AVAssetReader falha ao decodificar com a descrição fixa do MP4.
final class H264SubtitleFrames {
    struct Frame {
        let band: BurnedSubtitle.Band
        let time: CMTime
        let duration: CMTime
    }

    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private let area: CGRect
    private let error: BurnedSubtitle.ReadError
    private var session: VTDecompressionSession?
    private var activeFormat: CMVideoFormatDescription?
    private var containerFormat: CMVideoFormatDescription?
    private var pending: [Frame] = []
    private var lastTime: CMTime
    private let resumeAfter: CMTime

    init(asset: AVAsset, track: AVAssetTrack, name: String, area: CGRect, after time: CMTime) throws {
        error = .cannotOpen(name)
        guard let reader = try? AVAssetReader(asset: asset) else { throw error }
        self.reader = reader
        self.area = area
        resumeAfter = time
        lastTime = time
        output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw error }
        reader.add(output)
        guard reader.startReading() else { throw error }
    }

    deinit {
        reader.cancelReading()
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    func next() throws -> Frame? {
        // H.264 tem até 16 imagens no buffer de referência. Reservar os
        // dois campos de cada uma cobre também vídeo entrelaçado.
        while pending.count <= 32, let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let data = CMSampleBufferGetDataBuffer(sample),
                  let format = CMSampleBufferGetFormatDescription(sample) else { continue }
            try decode(sample, data: data, format: format)
        }
        guard reader.status != .failed else { throw error }
        guard let index = pending.indices.min(by: { pending[$0].time < pending[$1].time }) else { return nil }
        let frame = pending.remove(at: index)
        guard frame.time >= lastTime else { throw error }
        lastTime = frame.time
        return frame
    }

    private func decode(_ sample: CMSampleBuffer, data: CMBlockBuffer, format: CMVideoFormatDescription) throws {
        guard CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264 else { throw error }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[CFString: Any]]
        let isSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        let inBand = isSync ? Self.inBandFormat(data, format: format) : nil
        if containerFormat != format {
            containerFormat = format
            try configure(inBand ?? format)
        } else if let inBand, inBand != activeFormat {
            try configure(inBand)
        }
        guard let session, let activeFormat else { throw error }
        var input = sample
        if activeFormat != format {
            var timing = CMSampleTimingInfo(
                duration: CMSampleBufferGetDuration(sample),
                presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample),
                decodeTimeStamp: CMSampleBufferGetDecodeTimeStamp(sample)
            )
            var size = CMSampleBufferGetSampleSize(sample, at: 0)
            var updated: CMSampleBuffer?
            let status = CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: data, formatDescription: activeFormat,
                sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &updated
            )
            guard status == noErr, let updated else { throw error }
            input = updated
        }

        // Sem as flags assíncronas, o VideoToolbox conclui a chamada do
        // callback antes de devolver o controle.
        nonisolated(unsafe) var decoded: CVPixelBuffer?
        nonisolated(unsafe) var decoderStatus: OSStatus = noErr
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: input, flags: [], infoFlagsOut: nil) {
            status, _, pixels, _, _ in
            decoderStatus = status
            decoded = pixels
        }
        guard status == noErr, decoderStatus == noErr else { throw error }
        // O timestamp apresentado incorpora os cortes do contêiner. O
        // timestamp que o decodificador recebe pertence à faixa original.
        let time = CMSampleBufferGetOutputPresentationTimeStamp(sample)
        guard time.isNumeric, time > resumeAfter,
              attachments?.first?[kCMSampleAttachmentKey_DoNotDisplay] as? Bool != true else { return }
        guard let decoded else { throw error }
        guard let band = BurnedSubtitle.copyBand(decoded, area: area) else { return }
        pending.append(Frame(band: band, time: time, duration: CMSampleBufferGetOutputDuration(sample)))
    }

    private func configure(_ format: CMVideoFormatDescription) throws {
        if let session { VTDecompressionSessionInvalidate(session) }
        var replacement: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ] as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &replacement
        )
        guard status == noErr, let replacement else { throw error }
        session = replacement
        activeFormat = format
    }

    /// As amostras do MP4 têm NALs com prefixo de tamanho, inclusive quando
    /// o codificador grava SPS e PPS novos num quadro-chave.
    private static func inBandFormat(_ data: CMBlockBuffer,
                                     format: CMVideoFormatDescription) -> CMVideoFormatDescription? {
        var prefix = Int32(0)
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil,
            parameterSetSizeOut: nil, parameterSetCountOut: nil, nalUnitHeaderLengthOut: &prefix
        ) == noErr, (1...4).contains(prefix) else { return nil }
        let length = CMBlockBufferGetDataLength(data)
        guard length > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: length)
        let copied = bytes.withUnsafeMutableBytes { buffer in
            CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: length, destination: buffer.baseAddress!)
        }
        guard copied == noErr else { return nil }
        return bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return nil }
            let prefixLength = Int(prefix)
            var offset = 0
            var sps: [(UnsafePointer<UInt8>, Int)] = []
            var pps: [(UnsafePointer<UInt8>, Int)] = []
            while offset <= buffer.count - prefixLength {
                var size = 0
                for byte in buffer[offset..<(offset + prefixLength)] {
                    size = (size << 8) | Int(byte)
                }
                offset += prefixLength
                guard size > 0, size <= buffer.count - offset else { return nil }
                let parameter = (base + offset, size)
                switch buffer[offset] & 0x1f {
                case 7: sps.append(parameter)
                case 8: pps.append(parameter)
                default: break
                }
                offset += size
            }
            guard !sps.isEmpty, !pps.isEmpty else { return nil }
            let sets = sps + pps
            var result: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: sets.map(\.0),
                parameterSetSizes: sets.map(\.1), nalUnitHeaderLength: prefix, formatDescriptionOut: &result
            )
            return status == noErr ? result : nil
        }
    }
}
