import Foundation

@main
struct UpdateChecks {
    static func main() throws {
        let newer = [("1.3", "1.2"), ("1.10", "1.9"), ("2.0", "1.9.9"), ("1.2.1", "1.2")]
        for (a, b) in newer {
            precondition(UpdateChecker.isNewer(a, than: b))
            precondition(!UpdateChecker.isNewer(b, than: a))
        }
        for (a, b) in [("1.2", "1.2"), ("1.2.0", "1.2"), ("1.2", "1.2.0"),
                       ("beta", "1.2"), ("1.3-beta", "1.2"), ("1.3", ""), ("", "1.2")] {
            precondition(!UpdateChecker.isNewer(a, than: b))
        }

        func version(_ json: String) throws -> String {
            try UpdateChecker.version(fromRelease: Data(json.utf8))
        }
        let tagged = try version(#"{"tag_name": "v1.3", "name": "InHaus EQ 1.3", "draft": false}"#)
        let plain = try version(#"{"tag_name": "1.3.1"}"#)
        precondition(tagged == "1.3" && plain == "1.3.1")
        for bad in [#"{"tag_name": "nightly"}"#, #"{"message": "Not Found"}"#, "<html>"] {
            precondition((try? version(bad)) == nil)
        }
        print("Update version checks passed")
    }
}
