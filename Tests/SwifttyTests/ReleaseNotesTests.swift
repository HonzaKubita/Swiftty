import Foundation
import Testing
@testable import Swiftty

@Suite struct ReleaseNotesTests {
    private let notes = ReleaseNotes(markdown: """
        # Release notes

        About this file.

        ## 0.4.0

        Big one.

        ### New
        - a thing

        ## v0.3.1
        - a fix

        ## 0.3.0

        """)

    @Test func readsTheVersions() {
        // Newest first; what is above the first version is not notes; a version with nothing in it isn't one.
        #expect(notes.versions.map(\.number) == ["0.4.0", "0.3.1"])
        #expect(notes.version("0.4.0")?.text == "Big one.\n\n### New\n- a thing")
        #expect(notes.version("0.3.1")?.text == "- a fix" && notes.version("0.3.0") == nil)
        #expect(ReleaseNotes(markdown: "").versions.isEmpty)
    }

    @Test func showsAVersionsNotesOnceAfterAnUpdate() {
        // Updated from an older version (or from one before there were notes): this version's notes.
        #expect(notes.unseen(current: "0.4.0", seen: "0.3.1")?.number == "0.4.0")
        #expect(notes.unseen(current: "0.4.0", seen: "")?.number == "0.4.0")
        // Seen already, a first launch, or a version that came without notes: nothing.
        #expect(notes.unseen(current: "0.4.0", seen: "0.4.0") == nil)
        #expect(notes.unseen(current: "0.4.0", seen: nil) == nil)
        #expect(notes.unseen(current: "0.5.0", seen: "0.4.0") == nil)
    }

    @Test func notesThatWaitForTheirVersionAreNotShown() {
        let notes = ReleaseNotes(markdown: "# Notes\n\n## Unreleased\n\n- Soon.\n\n## 0.4.0\n\n- Now.\n")
        #expect(notes.versions == [.init(number: "0.4.0", text: "- Now.")])
    }

    @Test func theNotesTheAppCarriesCoverItsVersion() throws {
        // The file in the repository reads, and has a section for the version being built.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let version = try String(contentsOf: root.appendingPathComponent("VERSION"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let carried = ReleaseNotes(markdown: try String(contentsOf: root.appendingPathComponent("RELEASE_NOTES.md"), encoding: .utf8))
        #expect(carried.version(version) != nil, "RELEASE_NOTES.md needs a section for \(version)")
        #expect(ReleaseNotes.carried == carried)
    }
}
