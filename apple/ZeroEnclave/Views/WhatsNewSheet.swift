import SwiftUI

/// Shown once after an update that brings something worth knowing. New users never see it:
/// onboarding marks the current release as seen.
enum WhatsNew {
    /// Release whose news the sheet shows.
    static let version = "2026.12.3"
    static let key = "whatsNewSeen"

    static func shouldShow(_ defaults: UserDefaults = .standard) -> Bool {
        #if DEBUG
            if DemoMode.isRequested { return false }
        #endif
        return defaults.string(forKey: key) != version
    }

    static func markSeen(_ defaults: UserDefaults = .standard) {
        defaults.set(version, forKey: key)
    }
}

/// Swipeable pages, one per feature: a large preview drawn from app elements (follows language
/// and appearance), a title, one sentence and one action.
struct WhatsNewSheet: View {
    /// Setting up an Inner Enclave works from the main vault only.
    let canSetUpInnerEnclave: Bool
    let onInnerEnclave: () -> Void
    let onLink: () -> Void
    let onPremium: () -> Void

    @Environment(Entitlements.self) private var entitlements
    @Environment(\.dismiss) private var dismiss
    @State private var page = 0

    private enum Page: Int { case innerEnclave, link, earlyBird }

    private var pages: [Page] {
        var pages: [Page] = [.innerEnclave, .link]
        if entitlements.canActivatePreRelease { pages.append(.earlyBird) }
        return pages
    }

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $page) {
                ForEach(Array(pages.enumerated()), id: \.offset) { index, item in
                    content(item).tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            HStack(spacing: 8) {
                ForEach(pages.indices, id: \.self) { index in
                    Capsule()
                        .fill(index == page ? Theme.mint : Color.secondary.opacity(0.3))
                        .frame(width: index == page ? 22 : 8, height: 8)
                }
            }
            .animation(.snappy, value: page)
            .padding(.bottom, 16)
            .accessibilityHidden(true)

            Button {
                if page < pages.count - 1 {
                    withAnimation { page += 1 }
                } else {
                    dismiss()
                }
            } label: {
                Text(page < pages.count - 1 ? "Next" : "Done").frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .foregroundStyle(Theme.onAccent)
            .controlSize(.large)
            .padding(.horizontal, 24)
            .padding(.bottom, 8)
        }
        .overlay(alignment: .topTrailing) {
            Button("Close", systemImage: "xmark") { dismiss() }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .padding(16)
        }
        .presentationDragIndicator(.hidden)
        .onDisappear { WhatsNew.markSeen() }
    }

    @ViewBuilder
    private func content(_ item: Page) -> some View {
        switch item {
        case .innerEnclave:
            FeaturePage(
                badge: "New · Premium", title: "Inner Enclave",
                text: "The master password opens the main vault, the second password opens the Inner Enclave.",
                action: canSetUpInnerEnclave ? "Set up Inner Enclave" : nil,
                gradient: [Color(red: 0.16, green: 0.12, blue: 0.45), .indigo],
                perform: { dismiss(); onInnerEnclave() }
            ) { ScreenshotPhone(screen: "inner-enclave") { InnerEnclavePreview() } }
        case .link:
            FeaturePage(
                badge: "New", title: "Enclave Link",
                text: "Your vault on all your devices.",
                action: "Show Enclave Link",
                gradient: [Color(red: 0.48, green: 0.48, blue: 0.47), Color(red: 0.13, green: 0.13, blue: 0.13)],
                perform: { dismiss(); onLink() }
            ) { ScreenshotPhone(screen: "link") { LinkPreview() } }
        case .earlyBird:
            FeaturePage(
                badge: "Early Bird", title: "Premium free for 6 months",
                text: "Early Bird can be activated only until \(PreReleaseSource.earlyBirdLastDay).",
                action: "Activate", gradient: [Color(red: 0.35, green: 0.12, blue: 0.45), .pink],
                perform: { dismiss(); onPremium() }
            ) { EarlyBirdPreview() }
        }
    }
}

private struct FeaturePage<Preview: View>: View {
    let badge: LocalizedStringKey
    let title: LocalizedStringKey
    let text: LocalizedStringKey
    let action: LocalizedStringKey?
    let gradient: [Color]
    let perform: () -> Void
    @ViewBuilder let preview: Preview

    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 22) {
            ZStack {
                LinearGradient(colors: gradient, startPoint: .topLeading, endPoint: .bottomTrailing)
                preview
                    .scaleEffect(shown || reduceMotion ? 1 : 0.92)
                    .offset(y: shown || reduceMotion ? 0 : 40)
                    .opacity(shown || reduceMotion ? 1 : 0)
            }
            .frame(maxHeight: .infinity)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 36, bottomTrailingRadius: 36))
            .ignoresSafeArea(edges: .top)

            VStack(spacing: 10) {
                Text(badge)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(gradient.last ?? Theme.mint)
                Text(title)
                    .font(.largeTitle.bold())
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.7)
                    .lineLimit(2)
                Text(text)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let action {
                    Button(action, action: perform)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.mint)
                        .padding(.top, 4)
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 12)
        }
        .onAppear { withAnimation(.spring(duration: 0.6, bounce: 0.25)) { shown = true } }
    }
}

/// A real app screenshot (demo vault, bundled per language and appearance) in an iPhone frame
/// like the store images; the drawn preview stands in if the image is missing.
private struct ScreenshotPhone<Fallback: View>: View {
    let screen: String
    @ViewBuilder let fallback: Fallback

    @Environment(\.colorScheme) private var colorScheme

    private var image: UIImage? {
        let theme = colorScheme == .dark ? "dark" : "light"
        let languages = Bundle.main.preferredLocalizations + ["en"]
        for language in languages {
            let name = "whatsnew-\(screen)-\(language.prefix(2))-\(theme)"
            if let url = Bundle.main.url(forResource: name, withExtension: "jpg"),
                let image = UIImage(contentsOfFile: url.path)
            {
                return image
            }
        }
        return nil
    }

    var body: some View {
        if let image {
            // The whole iPhone fits into the coloured area, like the store images.
            GeometryReader { geo in
                let width = min(geo.size.width * 0.66, (geo.size.height - 40) / 2.24)
                phone(image, width: width)
                    .position(x: geo.size.width / 2, y: geo.size.height / 2 + 10)
            }
        } else {
            fallback
        }
    }

    private func phone(_ image: UIImage, width: CGFloat) -> some View {
        let bezel = width * 0.026
        let radius = width * 0.14
        return Image(uiImage: image)
            .resizable()
            .aspectRatio(1206 / 2622, contentMode: .fit)
            .frame(width: width)
            .clipShape(.rect(cornerRadius: radius))
            .overlay(alignment: .top) {
                Capsule()
                    .fill(.black)
                    .frame(width: width * 0.31, height: width * 0.31 / 3.38)
                    .padding(.top, width * 0.027)
            }
            .padding(bezel)
            .background(
                RoundedRectangle(cornerRadius: radius + bezel)
                    .fill(Color(red: 0.043, green: 0.043, blue: 0.047))
                    .overlay(
                        RoundedRectangle(cornerRadius: radius + bezel)
                            .strokeBorder(Color(red: 0.37, green: 0.37, blue: 0.39), lineWidth: 1.5)))
            .shadow(color: .black.opacity(0.35), radius: 24, y: 14)
            .accessibilityHidden(true)
    }
}

private struct InnerEnclavePreview: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.rectangle.stack.fill").font(.system(size: 88)).foregroundStyle(.white)
            Text("A hidden vault only you know about.")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white.opacity(0.9))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .shadow(color: .black.opacity(0.25), radius: 16, y: 8)
    }
}

private struct LinkPreview: View {
    var body: some View {
        AppMark(size: 120).shadow(color: .black.opacity(0.25), radius: 16, y: 8)
    }
}

private struct EarlyBirdPreview: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "gift.fill").font(.system(size: 64)).foregroundStyle(.white)
            Text("6").font(.system(size: 96, weight: .heavy, design: .rounded)).foregroundStyle(.white)
            Text("months of Premium").font(.title3.weight(.semibold)).foregroundStyle(.white.opacity(0.9))
        }
        .shadow(color: .black.opacity(0.25), radius: 16, y: 8)
    }
}
