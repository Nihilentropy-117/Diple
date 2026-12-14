import Foundation

/// The confirmation sound for a snip, built in memory so the app ships no audio assets:
/// two short rising tones, loud enough to hear over road noise without being a jolt.
public enum ChimeWAV {
    public static let sampleRate = 44_100

    public static func make() -> Data {
        wav(tone(frequency: 880, seconds: 0.09) + tone(frequency: 1320, seconds: 0.16))
    }

    /// "Speak now": three quick rising tones, distinct from the snip chime.
    public static func listenStart() -> Data {
        wav(tone(frequency: 660, seconds: 0.07) + tone(frequency: 880, seconds: 0.07) + tone(frequency: 1100, seconds: 0.12))
    }

    /// "Done listening": the same tones falling.
    public static func listenEnd() -> Data {
        wav(tone(frequency: 1100, seconds: 0.07) + tone(frequency: 880, seconds: 0.07) + tone(frequency: 660, seconds: 0.12))
    }

    static func wav(_ samples: [Int16]) -> Data {
        var data = Data()
        let byteCount = UInt32(samples.count * 2)
        func append32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append32(36 + byteCount)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append32(16)  // PCM header size
        append16(1)  // PCM
        append16(1)  // mono
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))  // bytes per second
        append16(2)  // block align
        append16(16)  // bits per sample
        data.append(contentsOf: Array("data".utf8))
        append32(byteCount)
        for s in samples { append16(UInt16(bitPattern: s)) }
        return data
    }

    static func tone(frequency: Double, seconds: Double) -> [Int16] {
        let count = Int(Double(sampleRate) * seconds)
        let fade = Double(sampleRate) * 0.008
        return (0..<count).map { i in
            let t = Double(i) / Double(sampleRate)
            // Short fades at both ends prevent clicks.
            let envelope = min(1, Double(i) / fade, Double(count - 1 - i) / fade)
            return Int16(sin(2 * .pi * frequency * t) * envelope * 0.5 * Double(Int16.max))
        }
    }
}
