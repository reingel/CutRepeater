import SwiftUI

/// CutRepeater ▸ Settings… (⌘,): the sentence-splitting settings of the open file (saved with
/// its boundaries). Changing one splits again, unless boundaries were edited by hand.
struct SettingsView: View {
    @Bindable var model: ProjectModel

    var body: some View {
        Form {
            Section {
                ParamSlider(title: tr("무음 기준", "Silence level"), value: $model.params.thresholdOffset, range: 4...30, step: 1,
                            format: { "+\(Int($0)) dB" },
                            help: tr("잡음 수준보다 이만큼 작은 소리까지 쉼으로 봅니다. 높이면 문장이 더 잘게 나뉩니다.", "Sound within this many dB of the noise floor counts as a pause. Higher values split sentences more finely."),
                            onCommit: model.autoSplit)
                ParamSlider(title: tr("최소 쉼", "Min pause"), value: $model.params.minSilence, range: 0.15...1.0, step: 0.05,
                            format: { String(format: tr("%.2f초", "%.2f s"), $0) },
                            help: tr("이보다 긴 쉼에서 문장을 나눕니다.", "Sentences are split at pauses longer than this."), onCommit: model.autoSplit)
                ParamSlider(title: tr("최소 문장", "Min sentence"), value: $model.params.minSentence, range: 0.5...4, step: 0.25,
                            format: { String(format: tr("%.2f초", "%.2f s"), $0) },
                            help: tr("이보다 짧은 문장은 이웃 문장과 합칩니다.", "Sentences shorter than this are merged with a neighbour."), onCommit: model.autoSplit)
                ParamSlider(title: tr("최대 문장", "Max sentence"), value: $model.params.maxSentence, range: 5...30, step: 1,
                            format: { String(format: tr("%.0f초", "%.0f s"), $0) },
                            help: tr("이보다 긴 문장은 그 안의 가장 긴 쉼에서 한 번 더 나눕니다.", "Sentences longer than this are split again at their longest pause."), onCommit: model.autoSplit)
                if model.subtitles != nil {
                    Toggle(isOn: Binding(get: { model.params.useSubtitles },
                                         set: { model.params.useSubtitles = $0; model.autoSplit() })) {
                        Text(model.isYouTube ? tr("자막 문장 경계도 구분선으로", "Also cut at subtitle sentences") : tr("자막(.srt) 경계도 구분선으로", "Also cut at subtitle (.srt) boundaries"))
                    }
                    .toggleStyle(.checkbox)
                    .help(tr("자막과 자막 사이에도 구분선을 넣습니다. 위치는 근처의 쉼에 맞춥니다.", "Adds boundaries between subtitles too, moved to the nearest pause."))
                }
            } header: {
                Text(tr("문장 나누기", "Sentence splitting"))
            } footer: {
                Text(model.envelope == nil
                     ? tr("파일을 열면 조정할 수 있습니다.", "Open a file to adjust these.")
                     : tr("지금 연 파일의 설정이며 구분선과 함께 저장됩니다. 바꾸면 다시 나눕니다(손으로 고친 구분선이 있으면 Split ⌘K).", "These belong to the open file and are saved with its boundaries. Changing one splits again (with hand-edited boundaries, press Split ⌘K)."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(model.envelope == nil)
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A labelled slider for one split setting; `onCommit` runs when the knob is released.
private struct ParamSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let format: (Double) -> String
    let help: String
    let onCommit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(format(value)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range, step: step) { editing in
                if !editing { onCommit() }
            }
            .controlSize(.small)
        }
        .help(help)
    }
}
