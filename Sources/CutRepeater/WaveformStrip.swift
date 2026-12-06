import SwiftUI

/// The audio waveform for the time slice t0...t1, drawn from the samples so it keeps the shape of
/// the signal at any zoom:
/// - several samples per point column: a bar from the lowest to the highest sample in the column;
/// - fewer: a line through the samples themselves.
/// Heights use a signed square root so quiet speech is still visible next to loud parts.
/// Parts quieter than the silence threshold are drawn grey, so the pauses the splitter looks for
/// are visible. Equatable so playhead updates do not redraw it.
struct WaveformStrip: View, Equatable {
    let envelope: Envelope?
    let t0: Double
    let t1: Double
    let threshold: Float?
    var speechColor: Color = Color(red: 0.35, green: 0.75, blue: 1.0)
    var silenceColor: Color = Color(white: 0.4)

    static func == (a: WaveformStrip, b: WaveformStrip) -> Bool {
        a.envelope === b.envelope && a.t0 == b.t0 && a.t1 == b.t1 && a.threshold == b.threshold
    }

    var body: some View {
        Canvas { context, size in
            guard let env = envelope, !env.samples.isEmpty, t1 > t0, size.width > 0 else { return }
            let samples = env.samples
            let rate = Double(Envelope.sampleRate)
            let mid = size.height / 2
            let half = Float(size.height / 2 - 1)
            let norm = 1 / (env.maxPeak * 32767)
            func y(_ v: Int16) -> CGFloat {
                let f = (abs(Float(v)) * norm).squareRoot() * half
                return mid - CGFloat(v < 0 ? -f : f)
            }
            func silent(_ sample: Int) -> Bool {
                guard let threshold else { return false }
                let hop = sample / Envelope.hopSamples
                return hop < env.count && env.db[hop] < threshold
            }
            let first = max(0, Int(t0 * rate)), last = min(samples.count - 1, Int((t1 * rate).rounded(.up)))
            guard first < last else { return }
            let pointsPerSample = size.width / CGFloat((t1 - t0) * rate)
            func x(_ i: Int) -> CGFloat { CGFloat(Double(i) / rate - t0) * size.width / CGFloat(t1 - t0) }

            var speech = Path(), silence = Path()
            if pointsPerSample >= 0.5 {
                // Zoomed far in: the signal itself.
                for i in first..<last {
                    let from = CGPoint(x: x(i), y: y(samples[i])), to = CGPoint(x: x(i + 1), y: y(samples[i + 1]))
                    if silent(i) {
                        silence.move(to: from); silence.addLine(to: to)
                    } else {
                        speech.move(to: from); speech.addLine(to: to)
                    }
                }
                context.stroke(silence, with: .color(silenceColor), lineWidth: 1)
                context.stroke(speech, with: .color(speechColor), lineWidth: 1.2)
                return
            }
            // One bar per column, from the lowest to the highest sample in it.
            let columns = Int(size.width.rounded(.up))
            let perColumn = (t1 - t0) * rate / Double(columns)
            for c in 0..<columns {
                let a = max(first, Int(t0 * rate + Double(c) * perColumn))
                let b = min(last + 1, max(a + 1, Int(t0 * rate + Double(c + 1) * perColumn)))
                guard a < samples.count, a < b else { break }
                var lo = samples[a], hi = samples[a]
                for i in a..<b {
                    let v = samples[i]
                    if v < lo { lo = v } else if v > hi { hi = v }
                }
                let top = y(hi), bottom = y(lo)
                let rect = CGRect(x: CGFloat(c), y: min(top, mid - 0.5), width: 1,
                                  height: max(bottom, mid + 0.5) - min(top, mid - 0.5))
                // Grey only when the whole column is quiet.
                var quiet = true
                var h = a / Envelope.hopSamples
                while quiet, h * Envelope.hopSamples < b {
                    if !silent(h * Envelope.hopSamples) { quiet = false }
                    h += 1
                }
                if quiet { silence.addRect(rect) } else { speech.addRect(rect) }
            }
            context.fill(silence, with: .color(silenceColor))
            context.fill(speech, with: .color(speechColor))
        }
        .background(Color(white: 0.08))
    }
}
