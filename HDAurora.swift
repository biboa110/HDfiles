//
//  HDAurora.swift
//  HD Files — design tokens for the shell
//
//  Sparse and editorial, in the spirit of a native document browser: one
//  canvas, large titles, hairline rules, a single ink accent, monospaced
//  metadata. No glows, no floating glass, no decorative gradients.
//

import SwiftUI
import UIKit

// MARK: - Tokens

enum Ink {
    private static func make(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            UIColor(hex: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }

    static let canvas = make(0xF6F5F2, 0x0B0C0E)
    static let surface = make(0xFFFFFF, 0x141519)
    static let raised = make(0xEEEDE8, 0x1B1D22)
    static let text = Color.primary
    static let secondary = Color.secondary
    static let tertiary = Color(uiColor: .tertiaryLabel)
    static let hairline = make(0xE2E0DA, 0x24262C)
    static let accent = make(0x0B6B5B, 0x50D3B6)      // ink teal
    static let warm = make(0xB4622A, 0xE8A05C)        // amber, for media
    static let rose = make(0xA63B5B, 0xE97FA0)
    static let indigo = make(0x3E4C8A, 0x8C9CF0)
    static let violet = make(0x6A3E8A, 0xB392F0)
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255.0,
                  green: CGFloat((hex >> 8) & 0xFF) / 255.0,
                  blue: CGFloat(hex & 0xFF) / 255.0,
                  alpha: 1)
    }
}

enum Space {
    static let screen: CGFloat = 16
    static let section: CGFloat = 28
    static let card: CGFloat = 16
    static let control: CGFloat = 10
}

enum Radius {
    static let control: CGFloat = 10
    static let card: CGFloat = 14
    static let sheet: CGFloat = 20
}

// MARK: - Canvas

/// A flat canvas. The only depth is a very soft wash at the top of the screen.
struct InkCanvas: View {
    var body: some View {
        ZStack(alignment: .top) {
            Ink.canvas
            LinearGradient(colors: [Ink.raised.opacity(0.55), .clear],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 240)
        }
        .ignoresSafeArea()
    }
}

// MARK: - Parts

struct Hairline: View {
    var body: some View {
        Rectangle()
            .fill(Ink.hairline)
            .frame(height: 1 / UIScreen.main.scale)
    }
}

struct SectionLabel: View {
    var text: String

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .tracking(1.1)
            .foregroundStyle(Ink.tertiary)
    }
}

struct StatusDot: View {
    var color: Color
    @State private var quiet = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .overlay {
                Circle()
                    .stroke(color.opacity(0.45), lineWidth: 1)
                    .scaleEffect(quiet ? 2.4 : 1)
                    .opacity(quiet ? 0 : 1)
            }
            .onAppear {
                withAnimation(.easeOut(duration: 2.2).repeatForever(autoreverses: false)) {
                    quiet = true
                }
            }
    }
}

/// Press feedback through a Button, not gestures: a zero-duration
/// long-press recognizer swallows the tap that follows it, which is why the
/// first Aurora build ignored every row.
struct Pressable<Content: View>: View {
    var action: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        Button {
            Haptics.select()
            action()
        } label: {
            content
        }
        .buttonStyle(QuietButtonStyle())
    }
}

struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.72 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

enum Haptics {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.4) }
    static func select() { UISelectionFeedbackGenerator().selectionChanged() }
}

/// A place the engine can open: symbol, name, path. No card, just a row of
/// content separated by a hairline, like a document browser.
struct PlaceRowLabel: View {
    var symbol: String
    var tint: Color
    var title: String
    var detail: String

    var body: some View {
        HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(tint)
                    .frame(width: 28, alignment: .center)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 16.5, weight: .regular))
                        .foregroundStyle(Ink.text)
                    Text(detail)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(Ink.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Ink.tertiary.opacity(0.8))
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
    }
}

struct PlaceRow: View {
    var symbol: String
    var tint: Color
    var title: String
    var detail: String
    var action: () -> Void

    var body: some View {
        Pressable(action: action) {
            PlaceRowLabel(symbol: symbol, tint: tint, title: title, detail: detail)
        }
    }
}

// MARK: - Tab bar

enum ShellTab: Int, CaseIterable, Identifiable {
    case home, apps, settings

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .home: return HDLocalized("Home")
        case .apps: return HDLocalized("Apps")
        case .settings: return HDLocalized("Settings")
        }
    }

    var symbol: String {
        switch self {
        case .home: return "house"
        case .apps: return "square.grid.2x2"
        case .settings: return "gearshape"
        }
    }

    var selectedSymbol: String {
        switch self {
        case .home: return "house.fill"
        case .apps: return "square.grid.2x2.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

struct InkTabBar: View {
    @Binding var selection: ShellTab

    var body: some View {
        VStack(spacing: 0) {
            Hairline()
            HStack(spacing: 0) {
                ForEach(ShellTab.allCases) { tab in
                    let active = tab == selection
                    Button {
                        Haptics.select()
                        selection = tab
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: active ? tab.selectedSymbol : tab.symbol)
                                .font(.system(size: 19, weight: .regular))
                            Text(tab.title)
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(active ? Ink.accent : Ink.tertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 9)
                        .padding(.bottom, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 2)
        }
        .background(.bar)
    }
}
