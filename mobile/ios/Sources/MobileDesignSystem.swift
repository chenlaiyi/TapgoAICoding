import SwiftUI
import UIKit

/// Re-enables the native interactive pop gesture on NavigationStack destinations that hide the bar.
private struct MobileSwipeBackController: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> HelperController { HelperController() }
    func updateUIViewController(_ uiViewController: HelperController, context: Context) {}

    final class HelperController: UIViewController, UIGestureRecognizerDelegate {
        private weak var attachedNavigationController: UINavigationController?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            enableSwipeBack()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            enableSwipeBack()
        }

        private func enableSwipeBack() {
            guard let nav = navigationController else { return }
            attachedNavigationController = nav
            nav.interactivePopGestureRecognizer?.isEnabled = true
            nav.interactivePopGestureRecognizer?.delegate = self
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let nav = attachedNavigationController else { return false }
            return nav.viewControllers.count > 1
        }
    }
}

extension View {
    /// Preserves the native left-edge swipe-to-go-back gesture when the navigation bar is hidden.
    func mobileSwipeBackEnabled() -> some View {
        background(MobileSwipeBackController().frame(width: 0, height: 0).allowsHitTesting(false))
    }
}

/// Subtle press feedback for custom card, chip, and list rows without changing layout geometry.
struct MobilePressedButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var pressedScale: CGFloat = 0.985
    var pressedOpacity: Double = 0.72

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? pressedOpacity : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Adaptive glass/material toast pill legible in both Light and Dark appearances without blocking taps.
struct MobileToastPill: View {
    let message: String
    var symbol: String = "checkmark.circle.fill"
    var tint: Color = .green

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
            Text(message)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .mobileGlass(in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.10), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
        .allowsHitTesting(false)
        .accessibilityAddTraits(.isStaticText)
    }
}

private struct MobileToastModifier: ViewModifier {
    @Binding var message: String?
    let topPadding: CGFloat
    let symbol: String
    let tint: Color

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let message {
                    MobileToastPill(message: message, symbol: symbol, tint: tint)
                        .padding(.horizontal, 20)
                        .padding(.top, topPadding)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .task(id: message) {
                            try? await Task.sleep(for: .milliseconds(1700))
                            if !Task.isCancelled {
                                withAnimation(.snappy(duration: 0.22)) {
                                    self.message = nil
                                }
                            }
                        }
                }
            }
            .animation(.snappy(duration: 0.22), value: message)
    }
}

extension View {
    /// Presents a transient non-blocking floating toast near the top of the view.
    func mobileToast(_ message: Binding<String?>, topPadding: CGFloat = 12,
                     symbol: String = "checkmark.circle.fill", tint: Color = .green) -> some View {
        modifier(MobileToastModifier(message: message, topPadding: topPadding, symbol: symbol, tint: tint))
    }
}

/// Soft light-band sweep suited for loading skeleton cards in both Light and Dark appearances.
private struct MobileSkeletonShimmerModifier: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if active && !reduceMotion {
            content.overlay {
                GeometryReader { geometry in
                    TimelineView(.animation) { context in
                        let width = max(geometry.size.width, 1)
                        let cycle: TimeInterval = 1.45
                        let elapsed = context.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: cycle)
                        let progress = elapsed / cycle
                        LinearGradient(stops: [
                            .init(color: .clear, location: 0),
                            .init(color: Color.white.opacity(colorScheme == .dark ? 0.14 : 0.62), location: 0.5),
                            .init(color: .clear, location: 1),
                        ], startPoint: .topLeading, endPoint: .bottomTrailing)
                        .frame(width: width * 0.75)
                        .offset(x: -width * 0.75 + (width * 1.75) * progress)
                    }
                }
                .mask(content)
                .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}

extension View {
    /// Sweeps a soft highlight band across skeleton placeholder shapes while loading.
    func mobileSkeletonShimmer(_ active: Bool) -> some View {
        modifier(MobileSkeletonShimmerModifier(active: active))
    }
}

/// Lightweight inline syntax highlighter for fenced code blocks with adaptive Light/Dark colors.
enum MobileSyntaxHighlighter {
    /// Renders highlighted code as a SwiftUI `AttributedString` for the active color scheme.
    static func highlight(_ source: String, language: String, colorScheme: ColorScheme) -> AttributedString {
        // Keep extremely large blocks fast by skipping per-token attributes above 12k chars.
        guard source.count <= 12_000 else { return AttributedString(source) }
        var result = AttributedString()
        for token in MobileSyntaxTokenizer.tokenize(source, language: language) {
            var part = AttributedString(token.text)
            if let color = color(for: token.kind, colorScheme: colorScheme) {
                part.foregroundColor = color
            }
            result.append(part)
        }
        return result
    }

    private static func color(for kind: MobileSyntaxTokenizer.TokenKind, colorScheme: ColorScheme) -> Color? {
        let dark = colorScheme == .dark
        switch kind {
        case .plain:
            return nil
        case .keyword:
            return dark ? Color(red: 0.99, green: 0.45, blue: 0.68) : Color(red: 0.68, green: 0.10, blue: 0.48)
        case .string:
            return dark ? Color(red: 0.99, green: 0.56, blue: 0.40) : Color(red: 0.77, green: 0.16, blue: 0.11)
        case .comment:
            return dark ? Color(red: 0.50, green: 0.56, blue: 0.62) : Color(red: 0.42, green: 0.47, blue: 0.52)
        case .number:
            return dark ? Color(red: 0.82, green: 0.75, blue: 0.45) : Color(red: 0.11, green: 0.25, blue: 0.76)
        case .type:
            return dark ? Color(red: 0.55, green: 0.82, blue: 0.98) : Color(red: 0.08, green: 0.43, blue: 0.56)
        }
    }
}
