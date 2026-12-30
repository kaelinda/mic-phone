import MicPhoneLink
import SwiftUI

extension MacRemote {
    var desktopMode: SetupMode {
        if let setup = phoneSetup { return setup.mode }
        if voiceMode { return .voice }
        return audioState == .idle ? .voice : .wireless
    }

    var desktopPreset: ShortcutPreset? {
        presets.first { $0.id == selectedPresetID }
    }
}

struct DesktopIcon: View {
    let symbol: String
    let color: Color

    init(_ symbol: String, color: Color = orange) {
        self.symbol = symbol
        self.color = color
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(color)
            .frame(width: 29, height: 29)
            .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
    }
}

extension View {
    func desktopGroup() -> some View {
        padding(.horizontal, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay {
                RoundedRectangle(cornerRadius: 15)
                    .strokeBorder(.primary.opacity(0.12)).allowsHitTesting(false)
            }
    }
}

struct DesktopKeyCap: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.system(size: 12, weight: .medium))
            .lineLimit(1).truncationMode(.middle).help(label)
            .foregroundStyle(.primary)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.12)))
    }
}

struct DesktopHero<Eyebrow: View, Actions: View>: View {
    let title: String
    let subtitle: String
    let active: Bool
    @ViewBuilder let eyebrow: () -> Eyebrow
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                eyebrow().font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(title).font(.system(size: 28, weight: .bold))
                    .lineLimit(2).minimumScaleFactor(0.8).help(title)
                Text(subtitle).foregroundStyle(.primary.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    actions()
                }
                .controlSize(.large)
                .padding(.top, 5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 26).padding(.vertical, 21)
            Spacer().frame(width: 170)
        }
        .frame(minHeight: 186)
        .background(alignment: .trailing) {
            GeometryReader { bounds in
                DeviceArtwork(active: active)
                    .frame(width: bounds.size.width * 0.56, height: bounds.size.height)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .background(.linearGradient(colors: [orange.opacity(0.044), orange.opacity(0.18)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(orange.opacity(0.12)).allowsHitTesting(false))
    }
}

/// Each bar is a 3 dB interval. The meter only reacts to actual incoming samples.
struct DesktopMeter: View {
    let level: Double

    var body: some View {
        let fraction = min(1, (20 * log10(max(0.001, level)) + 60) / 60)
        HStack(spacing: 2) {
            ForEach(0..<20, id: \.self) { i in
                let lit = Double(i) < fraction * 20
                Capsule().fill(lit ? orange : Color.secondary.opacity(0.25))
                    .frame(width: 2.4, height: lit ? 7 + CGFloat(i) * 0.62 : 4)
            }
        }
        .frame(height: 20)
        .accessibilityElement()
        .accessibilityLabel("输入电平")
        .accessibilityValue(Text(fraction, format: .percent))
    }
}
