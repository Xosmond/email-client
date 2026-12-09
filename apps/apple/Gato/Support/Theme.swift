import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Design palette (docs/design): ground #F5F5F7, ink #15171C, mute #62666F, lines #EFF0F2,
/// accent indigo #4F46E5. Dark variants keep the same hues.
enum Palette {
    static let ground = Color.dynamic(light: 0xF5F5F7, dark: 0x0E0F12)
    static let card = Color.dynamic(light: 0xFFFFFF, dark: 0x1A1C21)
    static let ink = Color.dynamic(light: 0x15171C, dark: 0xF2F3F5)
    static let ink2 = Color.dynamic(light: 0x3E434B, dark: 0xC9CCD2)
    static let mute = Color.dynamic(light: 0x62666F, dark: 0x9A9EA7)
    static let lines = Color.dynamic(light: 0xEFF0F2, dark: 0x2A2D33)
    static let chipBorder = Color.dynamic(light: 0xE3E4E8, dark: 0x33363D)
    static let segment = Color.dynamic(light: 0xE6E7EB, dark: 0x26282E)
    static let accent = Color(hex: 0x4F46E5)
    static let accentSoft = Color.dynamic(light: 0xEEF0FF, dark: 0x25234A)
    static let accentInk = Color.dynamic(light: 0x3730A3, dark: 0xC7C4FF)
    static let accentDeep = Color.dynamic(light: 0x312E81, dark: 0xD8D6FF)
    static let chevron = Color(hex: 0xA2A6AE)
    static let danger = Color(hex: 0xDC2626)
    static let slate = Color(hex: 0x475569)
    static let star = Color(hex: 0xF59E0B)
    static let okBg = Color.dynamic(light: 0xE8F7EE, dark: 0x163522)
    static let okFg = Color.dynamic(light: 0x166534, dark: 0x86EFAC)
    static let okDot = Color(hex: 0x22C55E)
    static let warnBg = Color.dynamic(light: 0xFEF6E0, dark: 0x3A2F12)
    static let warnFg = Color.dynamic(light: 0x854D0E, dark: 0xFDE68A)
    static let warnDot = Color(hex: 0xEAB308)
    static let errBg = Color.dynamic(light: 0xFEE2E2, dark: 0x3F1717)
    static let errFg = Color.dynamic(light: 0x991B1B, dark: 0xFCA5A5)

    /// Avatar colors of the design (bg, fg), picked deterministically per sender.
    static let avatars: [(Color, Color)] = [
        (.dynamic(light: 0xEEF0FF, dark: 0x2B2A55), .dynamic(light: 0x3730A3, dark: 0xC7C4FF)),
        (.dynamic(light: 0xFFF1E6, dark: 0x45291A), .dynamic(light: 0x9A3412, dark: 0xFDBA8C)),
        (.dynamic(light: 0xE6F6F4, dark: 0x163B37), .dynamic(light: 0x0F5E55, dark: 0x8FE3D7)),
        (.dynamic(light: 0xFCE7F3, dark: 0x44182E), .dynamic(light: 0x9D174D, dark: 0xF9A8D4)),
        (.dynamic(light: 0xE0F2FE, dark: 0x15324A), .dynamic(light: 0x075985, dark: 0x93C5FD)),
        (.dynamic(light: 0xF1F5F9, dark: 0x262B33), .dynamic(light: 0x334155, dark: 0xCBD5E1)),
    ]

    static func avatar(for key: String) -> (Color, Color) {
        var h: UInt32 = 2166136261
        for b in key.lowercased().utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return avatars[Int(h % UInt32(avatars.count))]
    }

    /// Soft background + strong foreground for an account chip ("Trabajo" in the reader).
    static func accountChip(_ hex: String) -> (bg: Color, fg: Color) {
        let base = Color(hexString: hex)
        return (base.opacity(0.14), base.mix(with: .black, by: 0.35))
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }

    init(hexString: String) {
        var clean = Substring(hexString)
        while let c = clean.first, c == "#" || c == " " { clean = clean.dropFirst() }
        self.init(hex: UInt32(clean, radix: 16) ?? 0x4F46E5)
    }

    /// Light/dark color. Both platform colors are built once: the provider runs on every
    /// resolve (each row, each frame while scrolling), so it must only pick one.
    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        #if canImport(UIKit)
        let l = UIColor(Color(hex: light)), d = UIColor(Color(hex: dark))
        return Color(UIColor { $0.userInterfaceStyle == .dark ? d : l })
        #else
        let l = NSColor(Color(hex: light)), d = NSColor(Color(hex: dark))
        return Color(NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? d : l })
        #endif
    }
}

/// Small status pill used in Buzones, Relay and the inbox header.
struct StatusPill: View {
    enum Tone { case ok, warn, error, neutral }
    var text: String
    var tone: Tone
    var size: CGFloat = 11

    var body: some View {
        let (bg, fg, dot): (Color, Color, Color) = switch tone {
        case .ok: (Palette.okBg, Palette.okFg, Palette.okDot)
        case .warn: (Palette.warnBg, Palette.warnFg, Palette.warnDot)
        case .error: (Palette.errBg, Palette.errFg, Palette.danger)
        case .neutral: (Palette.segment, Palette.mute, Palette.mute)
        }
        HStack(spacing: 5) {
            Circle().fill(dot).frame(width: 6, height: 6)
            Text(text).font(.system(size: size, weight: .semibold)).lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(bg, in: Capsule())
        .foregroundStyle(fg)
    }
}

struct AvatarView: View {
    var address: MailAddressLike
    var size: CGFloat = 34

    var body: some View {
        let (bg, fg) = Palette.avatar(for: address.key)
        Text(address.initials)
            .font(.system(size: size * 0.37, weight: .semibold))
            .frame(width: size, height: size)
            .background(bg, in: Circle())
            .foregroundStyle(fg)
            .accessibilityHidden(true)
    }
}

struct MailAddressLike {
    var key: String
    var initials: String
}

/// Rounded "tile" icon of the Buzones list.
struct Tile: View {
    var systemImage: String?
    var letter: String?
    var color: Color
    var size: CGFloat = 28

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.29, style: .continuous).fill(color)
            if let systemImage {
                Image(systemName: systemImage).font(.system(size: size * 0.5, weight: .semibold))
            } else if let letter {
                Text(letter).font(.system(size: size * 0.43, weight: .bold))
            }
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

enum DateLabels {
    static let es = Locale(identifier: "es_MX")
    // Built once: list rows format a date each time they appear while scrolling.
    private static let clock = Date.FormatStyle.dateTime.hour(.defaultDigits(amPM: .omitted)).minute()
        .locale(Locale(identifier: "es_ES"))
    private static let weekday = Date.FormatStyle.dateTime.weekday(.abbreviated).locale(es)
    private static let dayMonth = Date.FormatStyle.dateTime.day().month(.abbreviated).locale(es)

    /// Row time: "9:41" today/yesterday, "lun" this week, "12 nov" before.
    static func rowTime(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days <= 1 { return date.formatted(clock) }
        if days < 7 { return date.formatted(weekday).replacingOccurrences(of: ".", with: "") }
        return date.formatted(dayMonth).replacingOccurrences(of: ".", with: "")
    }

    enum Section: String, CaseIterable { case today = "Hoy", yesterday = "Ayer", week = "Esta semana", older = "Anteriores" }

    static func section(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> Section {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case ...0: return .today
        case 1: return .yesterday
        case 2..<7: return .week
        default: return .older
        }
    }

    /// "hoy 7:58", "ayer 18:20", "lun 16:02", "12 nov 2025".
    static func readerTime(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = date.formatted(clock)
        switch section(date, now: now, calendar: calendar) {
        case .today: return "hoy \(time)"
        case .yesterday: return "ayer \(time)"
        case .week: return rowTime(date, now: now, calendar: calendar) + " \(time)"
        case .older: return date.formatted(.dateTime.day().month(.abbreviated).year().locale(es))
        }
    }
}
