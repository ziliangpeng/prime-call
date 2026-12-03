import Testing
@testable import CallCore

@Test func versionIsScaffoldBaseline() {
    #expect(CallCore.version == SemanticVersion(major: 0, minor: 1, patch: 0))
}

@Test func semanticVersionFormatting() {
    #expect(SemanticVersion(major: 1, minor: 2, patch: 3).description == "1.2.3")
}

@Test func semanticVersionOrdering() {
    let earlier = SemanticVersion(major: 0, minor: 9, patch: 9)
    let later = SemanticVersion(major: 1, minor: 0, patch: 0)
    #expect(earlier < later)
    #expect(!(later < earlier))
}
