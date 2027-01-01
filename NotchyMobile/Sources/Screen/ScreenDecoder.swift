import CoreMedia
import Foundation

/// Turns the screen stream's binary payloads into sample buffers ready to display:
/// parameter sets become the format description, frames become CMSampleBuffers marked
/// to show immediately. Frames before the first keyframe of a format are dropped.
/// Uses only CoreMedia, so the same code can be checked against the Mac's encoder.
final class ScreenDecoder {
    private(set) var format: CMVideoFormatDescription?
    private var waitingForKeyframe = true

    enum Output {
        case sample(CMSampleBuffer)
        /// A frame arrived that can't be shown until the next keyframe.
        case needKeyframe
        case nothing
    }

    func reset() {
        format = nil
        waitingForKeyframe = true
    }

    /// After a decoding failure: show nothing until the next keyframe.
    func waitForKeyframe() {
        waitingForKeyframe = true
    }

    func handle(_ payload: Data) -> Output {
        guard let parsed = RemoteProtocol.parseScreenPayload(payload) else { return .nothing }
        switch parsed.kind {
        case .parameterSets:
            format = Self.makeFormat(RemoteProtocol.unpackParameterSets(parsed.data))
            waitingForKeyframe = true
            return .nothing
        case .frame:
            let keyframe = parsed.flags & RemoteProtocol.screenKeyframeFlag != 0
            guard let format else { return .needKeyframe }
            if waitingForKeyframe {
                guard keyframe else { return .needKeyframe }
                waitingForKeyframe = false
            }
            guard let sample = Self.makeSample(parsed.data, format: format, keyframe: keyframe, micros: parsed.time) else {
                waitingForKeyframe = true
                return .needKeyframe
            }
            return .sample(sample)
        }
    }

    static func makeFormat(_ sets: [Data]) -> CMVideoFormatDescription? {
        guard sets.count >= 2 else { return nil }
        // Keep every set's bytes alive while the pointers are used.
        let copies = sets.map { [UInt8]($0) }
        var format: CMVideoFormatDescription?
        let status: OSStatus = copies.withUnsafeBufferPointersArray { pointers in
            let sizes = copies.map(\.count)
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        }
        return status == noErr ? format : nil
    }

    static func makeSample(_ data: Data, format: CMVideoFormatDescription, keyframe: Bool, micros: UInt64) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block else { return nil }
        let copied = data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: CMTimeValue(micros), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = data.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !keyframe {
                CFDictionarySetValue(dictionary,
                                     Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }
}

private extension Array where Element == [UInt8] {
    /// Calls `body` with a pointer to each array's bytes, all valid at once.
    func withUnsafeBufferPointersArray<R>(_ body: ([UnsafePointer<UInt8>]) -> R) -> R {
        func recurse(_ index: Int, _ collected: [UnsafePointer<UInt8>]) -> R {
            if index == count { return body(collected) }
            return self[index].withUnsafeBufferPointer { buffer in
                recurse(index + 1, collected + [buffer.baseAddress!])
            }
        }
        return recurse(0, [])
    }
}
