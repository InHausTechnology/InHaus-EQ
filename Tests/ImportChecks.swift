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
        print("Output imports, migration, search isolation, duplicates and deletion passed")
    }
}
