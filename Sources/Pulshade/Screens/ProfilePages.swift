import SwiftUI
#if canImport(PulshadeShared)
import PulshadeShared
#endif

// The pieces the profile pages (Links, Notes, Collectibles) are built from, so each opens as a page of its own: a
// header that says what it's for, then the choices as cards rather than a lone button on an empty screen.

/// The top of a profile page: its picture, its name and one line about it.
struct PageHero<Art: View>: View {
    var title: String
    var text: String
    @ViewBuilder var art: Art

    var body: some View {
        VStack(spacing: 14) {
            art
            VStack(spacing: 6) {
                Text(title).font(.system(size: 24, weight: .bold)).foregroundStyle(Ink.text)
                Text(text)
                    .font(.system(size: 15))
                    .foregroundStyle(Ink.dim)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }
}

/// A rounded tile with a symbol on a soft gradient of its colour, glowing a little.
struct HeroIcon: View {
    var symbol: String
    var color: Color
    var size: CGFloat = 76

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        Image(systemName: symbol)
            .font(.system(size: size * 0.4, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(LinearGradient(colors: [color, color.opacity(0.72)], startPoint: .topLeading, endPoint: .bottomTrailing), in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.18), lineWidth: 1))
            .shadow(color: color.opacity(0.45), radius: size * 0.22, y: size * 0.1)
    }
}

/// A big choice on a page: its icon, what it is and what it covers, and a chevron.
struct ChoiceCard<Icon: View>: View {
    var title: String
    var subtitle: String
    var action: () -> Void
    @ViewBuilder var icon: Icon

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                icon
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(Ink.text)
                    Text(subtitle).font(.system(size: 13)).foregroundStyle(Ink.faint).lineLimit(2)
                }
                Spacer(minLength: 8)
                Image(systemName: "plus.circle.fill").font(.system(size: 22)).foregroundStyle(Ink.faint)
            }
            .padding(.horizontal, 14).padding(.vertical, 14)
            .frame(minHeight: 74)
            .background(Ink.surface, in: .rect(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Ink.line))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// One line of what something offers: a small icon, a name and a few words.
struct FeatureRow: View {
    var symbol: String
    var color: Color
    var title: String
    var text: String

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 36, height: 36)
                .background(color.opacity(0.15), in: .rect(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Ink.text)
                Text(text).font(.system(size: 13)).foregroundStyle(Ink.faint)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }
}

/// A fan of brand tiles, for the top of the Links page.
struct BrandFan: View {
    var kinds: [ProfileLinkKind] = [.x, .instagram, .github, .telegram, .bitcoin]
    var size: CGFloat = 50

    var body: some View {
        HStack(spacing: -size * 0.22) {
            ForEach(Array(kinds.enumerated()), id: \.offset) { i, kind in
                let middle = Double(kinds.count - 1) / 2
                BrandTile(kind: kind, size: size)
                    .padding(3)
                    .background(Ink.base, in: .rect(cornerRadius: size * 0.3, style: .continuous))
                    .rotationEffect(.degrees((Double(i) - middle) * 7))
                    .offset(y: abs(Double(i) - middle) * 5)
                    .zIndex(-abs(Double(i) - middle))
            }
        }
        .padding(.vertical, 6)
    }
}
