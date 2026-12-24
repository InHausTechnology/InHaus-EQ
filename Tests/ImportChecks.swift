import Foundation

@main
struct ImportChecks {
    @MainActor static func main() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let reference = HeadphoneProfile(name: "Reference", preampDB: -3, filters: [])
        let spare = HeadphoneProfile(name: "Spare", preampDB: -6, filters: [])
        let url = dir.appendingPathComponent("imported-headphones.json")
        try JSONEncoder().encode([reference, spare]).write(to: url)
        var device = DeviceProfile.flat
        device.headphone = reference
        try JSONEncoder().encode(["DAC": device]).write(to: dir.appendingPathComponent("profiles.json"))

        let catalog = AutoEQCatalog(directory: dir)
        precondition(catalog.imports(for: "DAC") == [reference])
        precondition(catalog.unassigned == [spare])
        precondition(catalog.imports(for: "Speakers").isEmpty)
        precondition(catalog.search("Reference").isEmpty && catalog.search("imported").isEmpty)
        _ = try catalog.saveImport(spare, for: "Speakers")
        _ = try catalog.saveImport(reference, for: "Speakers")
        _ = try catalog.saveImport(reference, for: "Speakers")
        precondition(catalog.imports(for: "Speakers") == [spare, reference])
        var alternate = reference
        alternate.preampDB = -7
        let renamed = try catalog.saveImport(alternate, for: "Speakers")
        precondition(renamed.name == "Reference (2)")
        try catalog.deleteImport(reference, for: "Speakers")
        let reopened = AutoEQCatalog(directory: dir)
        precondition(reopened.unassigned.isEmpty)
        precondition(reopened.imports(for: "DAC") == [reference])
        precondition(reopened.imports(for: "Speakers") == [spare, renamed])
        try checkParser()
        print("Output imports, migration, search isolation, duplicates and deletion passed")
    }

    @MainActor static func checkParser() throws {
        let many = (1...22).map { "Filter \($0): ON PK Fc \($0 * 100) Hz Gain 1.0 dB Q 1.00" }
        let long = try AutoEQParser.parseCounting((["Preamp: -6.4dB"] + many).joined(separator: "\n"), name: "Long")
        precondition(long.profile.preampDB == -6.4)
        precondition(long.profile.filters.count == 20 && long.skipped == 2)
        precondition(AutoEQParser.maxFilters + EQModel.frequencies.count <= Int(EQ_MAX_BANDS))

        let mixed = try AutoEQParser.parseCounting("""
        Preamp: -3 dB
        Filter 1: ON LS Fc 105Hz Gain 4.0 dB
        Filter 2: OFF PK Fc 1000 Hz Gain 2.0 dB Q 1.00
        Filter 3: ON LP Fc 18000 Hz
        Filter 4: ON PK Fc 2000 Hz Gain 2.0 dB
        """, name: "Mixed")
        precondition(mixed.profile.filters == [HeadphoneFilter(type: Int32(EQ_LOWSHELF.rawValue),
                                                               freqHz: 105, gainDB: 4, q: 0.707)])
        precondition(mixed.skipped == 2)

        func frequency(_ text: String) -> Float? {
            try? AutoEQParser.parse("Filter 1: ON PK Fc \(text) Gain 2.0 dB Q 1.00", name: "Fc").filters[0].freqHz
        }
        for text in ["1kHz", "1 kHz", "1KHZ", "1k", "1.0 kHz", "1000", "1000Hz", "1000 Hz", "1,000 Hz",
                     "1\u{00A0}000 Hz", "1\u{202F}kHz"] {
            precondition(frequency(text) == 1000, text)
        }
        precondition(frequency("1.5kHz") == 1500 && frequency("1,5 kHz") == 1500)
        precondition(frequency("10,000.0 Hz") == 10000 && frequency("63,5 Hz") == 63.5)
        // Anything unclear is left out and counted, never guessed.
        for text in ["1 000 Hz", "1e3 Hz", "1.000,5 Hz", "1mHz", "abc"] {
            precondition(frequency(text) == nil, text)
        }
        let unclear = try AutoEQParser.parseCounting("""
        Filter 1: ON PK Fc 1 000 Hz Gain 2.0 dB Q 1.00
        Filter 2: ON HSC Fc 10kHz Gain -2.0 dB Q 0.70
        """, name: "Unclear")
        precondition(unclear.profile.filters.map(\.freqHz) == [10000] && unclear.skipped == 1)
    }
}
