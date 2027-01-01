import SwiftUI

/// The look, after TrajectoryView: dark glass panels over a dark ground, one sky-blue accent.
enum Theme {
    static let ground = Color(red: 0x10 / 255, green: 0x14 / 255, blue: 0x18 / 255)        // #101418
    static let media = Color(red: 0x0b / 255, green: 0x0e / 255, blue: 0x12 / 255)         // #0b0e12
    static let glass = Color(red: 32 / 255, green: 32 / 255, blue: 32 / 255).opacity(0.84)
    static let line = Color.white.opacity(0.13)
    static let control = Color.white.opacity(0.09)
    static let controlLine = Color.white.opacity(0.18)
    static let muted = Color(red: 0xc3 / 255, green: 0xc3 / 255, blue: 0xc3 / 255)         // #c3c3c3
    static let accent = Color(red: 0x4c / 255, green: 0xc2 / 255, blue: 0xff / 255)        // #4cc2ff
    static let onAccent = Color(red: 0x00 / 255, green: 0x26 / 255, blue: 0x3a / 255)      // #00263a
    static let selected = accent.opacity(0.20)
    static let warn = Color(red: 0xff / 255, green: 0xb6 / 255, blue: 0x8f / 255)          // #ffb68f
    /// CutRepeater's own meanings, as on the Mac: bookmarks green, boundaries orange.
    static let bookmark = Color(red: 0x6f / 255, green: 0xd0 / 255, blue: 0x8c / 255)      // #6FD08C
    static let boundary = Color(red: 0xff / 255, green: 0x8a / 255, blue: 0x2a / 255)      // #FF8A2A
}

extension View {
    /// A dark glass panel: translucent, blurred, hairline edge, soft shadow.
    func glassPanel(cornerRadius: CGFloat = 14, shadow: Bool = false) -> some View {
        background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(Theme.glass))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(Theme.line))
                .shadow(color: .black.opacity(shadow ? 0.35 : 0), radius: 12, y: 8)
        }
    }
}

extension View {
    /// Liquid Glass on iOS 26 and later (interactive, it reacts to touches); the dark glass panel before.
    @ViewBuilder func liquidGlass(cornerRadius: CGFloat) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            glassPanel(cornerRadius: cornerRadius, shadow: true)
        }
    }
}

/// A round icon button; `on` gives the accent tint (a mode or toggle that is on).
struct IconButton: View {
    let systemImage: String
    let label: String
    var on = false
    var tint: Color = Theme.accent
    var size: CGFloat = 46
    var bordered = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(on ? tint : .white)
                .frame(width: size, height: size)
                .background(Circle().fill(on ? tint.opacity(0.2) : (bordered ? Theme.control : .clear)))
                .overlay(Circle().strokeBorder(bordered && !on ? Theme.controlLine : .clear))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// The accent play / pause button in the middle of the command pill.
struct PlayButton: View {
    let playing: Bool
    var size: CGFloat = 56
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: playing ? "pause.fill" : "play.fill")
                .font(.system(size: size * 0.4, weight: .bold))
                .foregroundStyle(Theme.onAccent)
                .frame(width: size, height: size)
                .background(Circle().fill(Theme.accent))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(playing ? tr("일시정지", "Pause") : tr("재생", "Play"))
    }
}

/// A category chip: filled with the accent when chosen.
struct Chip: View {
    let title: String
    let selected: Bool
    /// An item is held over it (dragged from the list: its playlists come up).
    var targeted = false
    /// Shown after the title, dimmer (a category's playlists).
    var count: Int?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 15, weight: selected ? .semibold : .regular))
                if let count {
                    Text("\(count)").font(.system(size: 13).monospacedDigit()).opacity(0.6)
                }
            }
                .foregroundStyle(selected ? Theme.onAccent : .white)
                .padding(.horizontal, 16).frame(height: 36)
                .background(Capsule().fill(selected ? Theme.accent : Theme.control))
                .overlay(Capsule().strokeBorder(selected ? .clear : Theme.controlLine))
                .overlay(Capsule().strokeBorder(Theme.accent, lineWidth: targeted ? 2 : 0))
                .scaleEffect(targeted ? 1.08 : 1)
                .animation(.snappy(duration: 0.15), value: targeted)
        }
        .buttonStyle(.plain)
    }
}

/// A message that shows for a while at the top (TrajectoryView's status line).
struct Toast: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(Theme.warn)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassPanel(cornerRadius: 10, shadow: true)
            .padding(.horizontal, 24)
    }
}
