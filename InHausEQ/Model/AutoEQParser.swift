//
//  AutoEQParser.swift
//  InHausEQ
//
//  Reads AutoEQ's "ParametricEQ.txt" (EqualizerAPO format):
//      Preamp: -6.4 dB
//      Filter 1: ON LSC Fc 105 Hz Gain 6.5 dB Q 0.70
//      Filter 2: ON PK Fc 3100 Hz Gain -3.2 dB Q 1.95
//

import Foundation

enum AutoEQParser {
    enum ParseError: LocalizedError {
        case noFilters

        var errorDescription: String? {
            "No EQ filters found. Use AutoEQ's ParametricEQ.txt (the EqualizerAPO format)."
        }
    }

    /// With the 10 sliders this stays within EQ_MAX_BANDS.
    static let maxFilters = 20

    static func parse(_ text: String, name: String) throws -> HeadphoneProfile {
        try parseCounting(text, name: name).profile
    }

    /// Also counts the active filters that couldn't be used: unsupported types, missing
    /// values, or more than `maxFilters`.
    static func parseCounting(_ text: String, name: String) throws -> (profile: HeadphoneProfile, skipped: Int) {
        var skipped = 0
        var preamp: Float = 0
        var filters: [HeadphoneFilter] = []

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == ":" }).map(String.init)
            guard let first = tokens.first?.lowercased() else { continue }

            if first == "preamp" {
                if let value = tokens.dropFirst().compactMap(leadingNumber).first {
                    preamp = clamp(value, -30, 10)
                }
            } else if first == "filter", isOn(tokens) {
                if filters.count < maxFilters, let filter = parseFilter(tokens) {
                    filters.append(filter)
                } else {
                    skipped += 1
                }
            }
        }

        guard !filters.isEmpty else { throw ParseError.noFilters }
        return (HeadphoneProfile(name: name, preampDB: preamp, filters: filters), skipped)
    }

    /// Parses the sample from the top of this file. Prints and returns the result.
    @discardableResult
    static func selfTest() -> Bool {
        let sample = """
        Preamp: -6.4 dB
        Filter 1: ON LSC Fc 105 Hz Gain 6.5 dB Q 0.70
        Filter 2: ON PK Fc 3100 Hz Gain -3.2 dB Q 1.95
        Filter 3: OFF PK Fc 8000 Hz Gain 2.0 dB Q 1.00
        """
        let ok: Bool
        if let p = try? parse(sample, name: "Test") {
            ok = p.filters.count == 2 && abs(p.preampDB + 6.4) < 0.001
                && p.filters[0].type == Int32(EQ_LOWSHELF.rawValue)
                && abs(p.filters[1].freqHz - 3100) < 0.001
        } else {
            ok = false
        }
        print("AutoEQParser self-test: \(ok ? "PASS" : "FAIL")")
        return ok
    }

    // MARK: - Private

    /// Filters marked OFF are meant to be left out.
    private static func isOn(_ tokens: [String]) -> Bool {
        tokens.contains { $0.uppercased() == "ON" }
    }

    /// Reads "-6.4", "-6.4dB" or "105Hz".
    private static func leadingNumber(_ token: String) -> Float? {
        let digits = token.replacingOccurrences(of: "\u{2212}", with: "-").prefix { "+-.0123456789".contains($0) }
        guard let value = Float(digits), value.isFinite else { return nil }
        return value
    }

    private static func parseFilter(_ tokens: [String]) -> HeadphoneFilter? {
        let upper = tokens.map { $0.uppercased() }

        let type: EQFilterType
        if upper.contains("PK") || upper.contains("PEQ") {
            type = EQ_PEAK
        } else if upper.contains("LSC") || upper.contains("LS") {
            type = EQ_LOWSHELF
        } else if upper.contains("HSC") || upper.contains("HS") {
            type = EQ_HIGHSHELF
        } else {
            return nil   // low-pass, high-pass etc. aren't supported
        }

        guard let fc = frequency(upper),
              let gain = number(after: "GAIN", upper: upper, tokens: tokens) else { return nil }
        // Equalizer APO shelves may leave out Q; 0.707 is close to its default slope.
        let shelfQ: Float? = upper.contains("Q") || type == EQ_PEAK ? nil : 0.707
        guard let q = number(after: "Q", upper: upper, tokens: tokens) ?? shelfQ else { return nil }

        return HeadphoneFilter(type: Int32(type.rawValue),
                               freqHz: clamp(fc, 20, 20000),
                               gainDB: clamp(gain, -20, 20),
                               q: clamp(q, 0.1, 10))
    }

    /// Reads the value after "Fc" in Hz: "105", "105Hz", "1kHz", "1.5 kHz", "1k", "1,000 Hz".
    /// nil for anything it isn't sure about, so the filter is reported as left out instead of
    /// being applied at the wrong frequency.
    private static func frequency(_ upper: [String]) -> Float? {
        guard let i = upper.firstIndex(of: "FC"), i + 1 < upper.count else { return nil }
        // Some programs separate thousands with a kind of space that doesn't break a line.
        var digits = upper[i + 1].filter { $0 != "\u{00A0}" && $0 != "\u{202F}" }
        var unit = String(digits.drop { "+.,0123456789".contains($0) })
        digits.removeLast(unit.count)
        if unit.isEmpty, i + 2 < upper.count {
            let next = upper[i + 2]
            if next.first?.isNumber == true { return nil }   // "1 000 Hz"
            if next == "KHZ" || next == "K" { unit = next }
        }
        // "1,000" is a thousand. Any other comma is a decimal point: "63,8".
        let isThousands = digits.range(of: #"^[0-9]{1,3}(,[0-9]{3})+(\.[0-9]*)?$"#, options: .regularExpression) != nil
        digits = digits.replacingOccurrences(of: ",", with: isThousands ? "" : ".")
        guard let value = Float(digits), value.isFinite else { return nil }
        switch unit {
        case "", "HZ": return value
        case "K", "KHZ": return value * 1000
        default: return nil
        }
    }

    private static func number(after key: String, upper: [String], tokens: [String]) -> Float? {
        guard let i = upper.firstIndex(of: key), i + 1 < tokens.count else { return nil }
        return leadingNumber(tokens[i + 1])
    }

    private static func clamp(_ v: Float, _ lo: Float, _ hi: Float) -> Float {
        min(max(v, lo), hi)
    }
}
