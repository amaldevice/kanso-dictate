import Foundation

/// Converts normalized Float32 recorder samples (16 kHz mono) to
/// little-endian PCM16, plus parameterized frame subdivision for
/// providers that want smaller frames than the ~1 second recorder chunk.
///
/// The one Float-to-PCM16 encoder (`WAVWriter` uses it too, so live and
/// batch audio are identical): clamp to [-1, 1] *before*
/// the `Int16` cast with a 32767 scale, so full-scale and over-range
/// values clip instead of wrapping (Swift traps on out-of-range
/// float-to-int conversion). NaN becomes silence.
public enum PCM16Converter {

    /// Headerless little-endian PCM16 for a sample buffer.
    public static func pcm16Data(from samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped: Float = sample.isNaN ? 0 : max(-1.0, min(1.0, sample))
            let int16Sample = Int16(clamped * 32767.0)
            var le = int16Sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Splits samples into consecutive frames of `frameSizeSamples`
    /// (the last frame may be short). A non-positive frame size yields
    /// the whole buffer as a single frame; empty input yields no frames.
    public static func subdividedFrames(from samples: [Float], frameSizeSamples: Int) -> [[Float]] {
        guard !samples.isEmpty else { return [] }
        guard frameSizeSamples > 0 else { return [samples] }
        var frames: [[Float]] = []
        var start = 0
        while start < samples.count {
            let end = min(start + frameSizeSamples, samples.count)
            frames.append(Array(samples[start..<end]))
            start = end
        }
        return frames
    }

    /// Subdivides then converts each frame to little-endian PCM16.
    public static func pcm16Frames(from samples: [Float], frameSizeSamples: Int) -> [Data] {
        subdividedFrames(from: samples, frameSizeSamples: frameSizeSamples).map { pcm16Data(from: $0) }
    }
}
