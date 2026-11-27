import Foundation

/// HDR10 static metadata in the form CoreMedia takes: the payloads of HEVC's
/// mastering display colour volume and content light level SEI messages.
///
/// Matroska and MP4 can declare both in the container, and libavformat hands
/// those over as side data. A disc remux does not: its values exist only in
/// the SEI of each key frame, and VideoToolbox does not copy them from there
/// onto the frames it decodes. Without them the display tone maps a title
/// without knowing what it was mastered for.
nonisolated struct HDRStaticMetadata: Equatable {
    /// 24 bytes: the `mdcv` payload.
    var masteringDisplay: Data?
    /// 4 bytes: the `clli` payload.
    var contentLight: Data?

    var isComplete: Bool { masteringDisplay != nil && contentLight != nil }

    /// These values, with `other`'s where this has none.
    func filled(from other: HDRStaticMetadata) -> HDRStaticMetadata {
        HDRStaticMetadata(
            masteringDisplay: masteringDisplay ?? other.masteringDisplay,
            contentLight: contentLight ?? other.contentLight
        )
    }

    /// From the SEI units an `hvcC` may carry beside its parameter sets.
    static func read(hvcC: Data) -> HDRStaticMetadata {
        var metadata = HDRStaticMetadata()
        // 22 bytes of fixed header, then numOfArrays and the arrays.
        guard hvcC.count > 22 else { return metadata }
        hvcC.withUnsafeBytes { bytes in
            var offset = 23
            for _ in 0..<Int(bytes[22]) {
                guard offset + 3 <= bytes.count else { return }
                let nalType = bytes[offset] & 0x3F
                let count = Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2])
                offset += 3
                for _ in 0..<count {
                    guard offset + 2 <= bytes.count else { return }
                    let length = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
                    offset += 2
                    guard offset + length <= bytes.count else { return }
                    if nalType == prefixSEI {
                        metadata.take(prefixSEI: UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + length)]))
                    }
                    offset += length
                }
            }
        }
        return metadata
    }

    /// From the prefix SEI of one access unit. `nalLengthSize` is nil for a
    /// payload that delimits its units with start codes.
    static func read(hevcAccessUnit payload: UnsafeRawBufferPointer, nalLengthSize: Int?) -> HDRStaticMetadata {
        var metadata = HDRStaticMetadata()
        if let nalLengthSize {
            _ = HEVCNALUnitRewriter.rewrite(payload: payload, lengthSize: nalLengthSize) { nalType, unit in
                if nalType == prefixSEI { metadata.take(prefixSEI: unit) }
                return .keep
            }
        } else {
            for unit in AnnexBStream.nalUnits(in: payload)
            where unit.count > 2 && (payload[unit.lowerBound] >> 1) & 0x3F == prefixSEI {
                metadata.take(prefixSEI: UnsafeRawBufferPointer(rebasing: payload[unit]))
            }
        }
        return metadata
    }

    private static let prefixSEI: UInt8 = 39
    private static let masteringDisplayType = 137
    private static let contentLightType = 144
    private static let masteringDisplaySize = 24
    private static let contentLightSize = 4

    /// Keeps the first of each message. A message of another size is not
    /// the one CoreMedia reads, so it is passed over.
    private mutating func take(prefixSEI unit: UnsafeRawBufferPointer) {
        guard unit.count > 2 else { return }
        let rbsp = ClosedCaptionExtractor.rbsp(unit, dropping: 2)
        var index = rbsp.startIndex
        // A type or a size is a run of 0xFF bytes and one that is not.
        func coded() -> Int? {
            var value = 0
            while index < rbsp.endIndex {
                let byte = rbsp[index]
                index += 1
                value += Int(byte)
                if byte != 0xFF { return value }
            }
            return nil
        }
        // The last byte is the trailing bits, never a message.
        while rbsp.endIndex - index >= 2 {
            guard let type = coded(), let size = coded(), size <= rbsp.endIndex - index else { return }
            let message = rbsp[index..<(index + size)]
            index += size
            if type == Self.masteringDisplayType, size == Self.masteringDisplaySize, masteringDisplay == nil {
                masteringDisplay = Data(message)
            } else if type == Self.contentLightType, size == Self.contentLightSize, contentLight == nil {
                contentLight = Data(message)
            }
        }
    }
}
