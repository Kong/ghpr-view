import AppKit
import Foundation

/// A colour reduced to 8-bit sRGB, so two spellings of the same colour (`blue` and `#007AFF`)
/// compare equal. Every "do these profiles share a colour" question goes through this type, which
/// keeps the answer independent of the colour space AppKit happens to resolve a name in.
struct ProfileAccentSignature: Hashable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8
    let alpha: UInt8
}

/// The vocabulary automatic assignment draws from.
///
/// The quick colours are the ones Settings offers as swatches, in the order an automatic profile
/// tries them. Beyond that list the palette keeps generating hues, so "more profiles than swatches"
/// still gives every profile a distinguishable colour instead of wrapping around to a used one.
enum ProfileAccentPalette {
    /// Quick colours, in allocation order. The names match `ProfileAccent.color(for:)`.
    static let quickColorNames = [
        "blue", "teal", "cyan", "green", "mint", "yellow",
        "orange", "red", "pink", "purple", "indigo", "brown"
    ]

    /// Every value `ProfileAccent.color(for:)` treats as a name. What the name *looks like* is asked
    /// of AppKit, not guessed at: `systemBlue` resolves to different sRGB values per appearance and
    /// per OS version, and occupancy has to follow the pixels the app actually draws.
    static let namedAccentNames: Set<String> = [
        "blue", "teal", "cyan", "green", "mint", "yellow", "orange", "red",
        "pink", "purple", "indigo", "brown", "gray", "grey", "graphite"
    ]

    /// How many generated candidates allocation tries before it stops looking for a free one. The
    /// search must end: a pathological list that fills every candidate falls back to the next
    /// deterministic colour instead of looping.
    static let generatedSearchLimit = 512

    /// A single signature for a stored accent value (a name or `#RRGGBB` / `#RRGGBBAA`), or nil
    /// when the value is empty or not a colour this build understands. A name resolves in the light
    /// system appearance.
    static func signature(forAccent value: String?) -> ProfileAccentSignature? {
        guard let raw = value.map(normalized), !raw.isEmpty else { return nil }
        if namedAccentNames.contains(raw) {
            guard let color = ProfileAccent.color(for: raw) else { return nil }
            return resolvedSignature(of: color, appearanceName: .aqua) ?? signature(ofColor: color)
        }
        return signature(forHex: raw)
    }

    /// Every signature one accent spelling stands for: a name stands for what AppKit draws in both
    /// system appearances, a hex value for itself. Planning uses this set, so a manual colour blocks
    /// the automatic assignment whichever spelling either side uses.
    static func signatures(forAccent value: String?) -> Set<ProfileAccentSignature> {
        guard let raw = value.map(normalized), !raw.isEmpty else { return [] }
        if namedAccentNames.contains(raw) {
            guard let color = ProfileAccent.color(for: raw) else { return [] }
            return drawnSignatures(of: color)
        }
        return signature(forHex: raw).map { [$0] } ?? []
    }

    /// Every colour AppKit draws for `color` in the light and dark system appearances. The same
    /// catalog colour has different sRGB values in each, and an automatic profile must avoid both.
    static func drawnSignatures(of color: NSColor) -> Set<ProfileAccentSignature> {
        var signatures: Set<ProfileAccentSignature> = []
        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            if let signature = resolvedSignature(of: color, appearanceName: appearanceName) {
                signatures.insert(signature)
            }
        }
        if signatures.isEmpty, let fallback = signature(ofColor: color) {
            signatures.insert(fallback)
        }
        return signatures
    }

    /// The sRGB signature of a concrete colour, or nil when it cannot be converted.
    static func signature(ofColor color: NSColor) -> ProfileAccentSignature? {
        guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
        func channel(_ value: CGFloat) -> UInt8 {
            UInt8(max(0, min(255, (value * 255).rounded())))
        }
        return ProfileAccentSignature(
            red: channel(srgb.redComponent),
            green: channel(srgb.greenComponent),
            blue: channel(srgb.blueComponent),
            alpha: channel(srgb.alphaComponent)
        )
    }

    private static func resolvedSignature(
        of color: NSColor,
        appearanceName: NSAppearance.Name
    ) -> ProfileAccentSignature? {
        guard let appearance = NSAppearance(named: appearanceName) else { return nil }
        var resolved: ProfileAccentSignature?
        appearance.performAsCurrentDrawingAppearance {
            resolved = signature(ofColor: color)
        }
        return resolved
    }

    /// The `index`-th generated colour: the golden angle walks the hue circle, so consecutive
    /// entries land far apart and a dozen of them stay easy to tell apart. Reproducible by
    /// construction — no clock, no randomness.
    static func generatedAccent(at index: Int) -> String {
        let goldenAngle = 0.6180339887498949
        let hue = (goldenAngle * Double(index + 1)).truncatingRemainder(dividingBy: 1)
        let rgb = rgbFromHue(hue: hue, saturation: 0.62, value: 0.92)
        return String(format: "#%02X%02X%02X", rgb.red, rgb.green, rgb.blue)
    }

    /// Candidates after the pretty search window. Multiplication by a fixed odd constant is a
    /// bijection on the 24-bit RGB cube, so this walks every colour exactly once: a finite occupied
    /// set always leaves a free colour inside the walk, which is what makes the search terminate.
    static func exhaustiveAccent(at step: Int) -> String {
        let multiplier: UInt32 = 0x9E3779
        let offset: UInt32 = 0x5A3C1
        let packed = ((UInt32(truncatingIfNeeded: step) &+ offset) &* multiplier) & 0xFF_FFFF
        return String(format: "#%06X", packed)
    }

    static func signature(forHex hex: String) -> ProfileAccentSignature? {
        var digits = normalized(hex)
        if digits.hasPrefix("#") { digits.removeFirst() }
        guard digits.count == 6 || digits.count == 8,
              digits.allSatisfy(\.isHexDigit),
              let packed = UInt32(digits, radix: 16)
        else { return nil }
        let hasAlpha = digits.count == 8
        return ProfileAccentSignature(
            red: UInt8((packed >> (hasAlpha ? 24 : 16)) & 0xFF),
            green: UInt8((packed >> (hasAlpha ? 16 : 8)) & 0xFF),
            blue: UInt8((packed >> (hasAlpha ? 8 : 0)) & 0xFF),
            alpha: hasAlpha ? UInt8(packed & 0xFF) : 255
        )
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func rgbFromHue(
        hue: Double,
        saturation: Double,
        value: Double
    ) -> (red: UInt8, green: UInt8, blue: UInt8) {
        let sector = hue * 6
        let index = Int(sector)
        let fraction = sector - Double(index)
        let p = value * (1 - saturation)
        let q = value * (1 - saturation * fraction)
        let t = value * (1 - saturation * (1 - fraction))
        let rgb: (Double, Double, Double)
        switch index % 6 {
        case 0: rgb = (value, t, p)
        case 1: rgb = (q, value, p)
        case 2: rgb = (p, value, t)
        case 3: rgb = (p, q, value)
        case 4: rgb = (t, p, value)
        default: rgb = (value, p, q)
        }
        func channel(_ component: Double) -> UInt8 {
            UInt8(max(0, min(255, (component * 255).rounded())))
        }
        return (channel(rgb.0), channel(rgb.1), channel(rgb.2))
    }
}

/// The colour every profile is drawn with, decided once for a whole document.
///
/// `accent` stays optional in the file: nil means "automatic". A plan resolves that to a concrete
/// name or generated hex per profile, so the switcher, the menu dots and the panel's accent bar all
/// read the same answer from the same document — nothing recomputes a colour from a stale draft.
struct ProfileAccentPlan {
    /// Effective accent per profile id: a name or `#RRGGBB`, only for profiles that have a colour.
    private let accents: [String: String]
    /// Profiles whose stored accent is set but is not a colour this build knows: they draw the
    /// system accent. The plan reserves what AppKit actually draws for it, so automatic profiles
    /// avoid that colour too.
    private let systemFallbackIDs: Set<String>
    /// Every colour the plan uses, including automatic assignments. `nextAutomaticAccent` starts
    /// after these.
    private let occupied: Set<ProfileAccentSignature>

    fileprivate init(
        accents: [String: String],
        systemFallbackIDs: Set<String>,
        occupied: Set<ProfileAccentSignature>
    ) {
        self.accents = accents
        self.systemFallbackIDs = systemFallbackIDs
        self.occupied = occupied
    }

    /// The profile's accent string, or nil when it draws the system accent.
    func accent(forProfileID id: String) -> String? {
        systemFallbackIDs.contains(id) ? nil : accents[id]
    }

    /// The profile's colour, falling back to the system accent.
    func color(forProfileID id: String) -> NSColor {
        ProfileAccent.color(for: accent(forProfileID: id)) ?? .controlAccentColor
    }

    /// What a profile this document does not contain yet would get: the first quick colour nobody
    /// uses, else the next generated one.
    func nextAutomaticAccent() -> String {
        if let free = ProfileAccentPalette.quickColorNames.first(where: {
            ProfileAccentPalette.signatures(forAccent: $0).isDisjoint(with: occupied)
        }) {
            return free
        }
        return ProfileAccentAssignment.firstFreeGeneratedColor(in: occupied)
    }
}

/// Decides the colours of a whole document in one pass.
///
/// Rules, in order:
/// 1. A stored accent that parses is kept exactly (manual colours never move).
/// 2. A stored accent that does not parse draws the system accent; the colour AppKit draws for it
///    is reserved, so an automatic profile does not land on it.
/// 3. A profile with no accent is automatic: it takes the first quick colour no other profile uses,
///    then generated colours once the quick list is exhausted. Profiles are walked in document
///    order, so the same document always produces the same colours.
enum ProfileAccentAssignment {
    static func plan(for profiles: [Profile]) -> ProfileAccentPlan {
        var occupied: Set<ProfileAccentSignature> = []
        var accents: [String: String] = [:]
        var systemFallbackIDs: Set<String> = []

        for profile in profiles {
            guard let raw = profile.accent?
                .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty
            else { continue }
            let signatures = ProfileAccentPalette.signatures(forAccent: raw)
            if !signatures.isEmpty {
                accents[profile.id] = raw
                occupied.formUnion(signatures)
            } else {
                systemFallbackIDs.insert(profile.id)
            }
        }

        // A profile this build does not understand draws the system accent. That colour is on
        // screen, so an automatic profile must not be assigned something that looks the same.
        if !systemFallbackIDs.isEmpty {
            occupied.formUnion(ProfileAccentPalette.drawnSignatures(of: .controlAccentColor))
        }

        var claimed: Set<ProfileAccentSignature> = []
        for profile in profiles where accents[profile.id] == nil
            && !systemFallbackIDs.contains(profile.id) {
            let name = firstFreeQuickColor(in: occupied.union(claimed))
                ?? firstFreeGeneratedColor(in: occupied.union(claimed))
            accents[profile.id] = name
            claimed.formUnion(ProfileAccentPalette.signatures(forAccent: name))
        }

        return ProfileAccentPlan(
            accents: accents,
            systemFallbackIDs: systemFallbackIDs,
            occupied: occupied.union(claimed)
        )
    }

    /// The accent a profile takes when it is automatic — or would take if the profile at
    /// `profileID` switched back to automatic. A new profile (`profileID == nil`) is assigned
    /// after every profile in `profiles`.
    static func automaticAccent(forProfileID profileID: String?, among profiles: [Profile]) -> String {
        if let profileID, let index = profiles.firstIndex(where: { $0.id == profileID }) {
            var adjusted = profiles
            adjusted[index].accent = nil
            let plan = plan(for: adjusted)
            return plan.accent(forProfileID: profileID) ?? ProfileAccentPalette.quickColorNames[0]
        }
        return plan(for: profiles).nextAutomaticAccent()
    }

    /// The colour a profile is drawn with.
    static func effectiveAccent(forProfileID id: String, among profiles: [Profile]) -> String? {
        plan(for: profiles).accent(forProfileID: id)
    }

    static func effectiveColor(forProfileID id: String, among profiles: [Profile]) -> NSColor {
        plan(for: profiles).color(forProfileID: id)
    }

    private static func firstFreeQuickColor(
        in occupied: Set<ProfileAccentSignature>
    ) -> String? {
        ProfileAccentPalette.quickColorNames.first { name in
            ProfileAccentPalette.signatures(forAccent: name).isDisjoint(with: occupied)
        }
    }

    fileprivate static func firstFreeGeneratedColor(
        in occupied: Set<ProfileAccentSignature>
    ) -> String {
        var step = 0
        while true {
            // The pretty window first; past it, the exhaustive walk over the whole RGB cube.
            // Every candidate is checked against the occupied set, including the first one after
            // the window — returning an unchecked colour there is how two profiles end up alike.
            let candidate = step < ProfileAccentPalette.generatedSearchLimit
                ? ProfileAccentPalette.generatedAccent(at: step)
                : ProfileAccentPalette.exhaustiveAccent(
                    at: step - ProfileAccentPalette.generatedSearchLimit
                )
            if ProfileAccentPalette.signatures(forAccent: candidate).isDisjoint(with: occupied) {
                return candidate
            }
            step += 1
        }
    }
}
