import Testing
@testable import KomaCore

@Test func komaCoreVersionMatchesMilestoneTarget() {
    #expect(KomaCoreVersion.current == "0.2.0")
}
