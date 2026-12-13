import Testing
@testable import RemoteCoderCore

struct HTMLVisualInlineHeightTests {
    @Test func includesExactlyThreeTranscriptHeights() {
        #expect(HTMLVisualInlineHeight.fits(1800, transcriptHeight: 600))
        #expect(!HTMLVisualInlineHeight.fits(1801, transcriptHeight: 600))
    }

    @Test func keyboardShrinkKeepsTheLargestHeightUntilTheWidthChanges() {
        var height = HTMLVisualTranscriptHeight()
        height.observe(height: 0, width: 390)
        #expect(height.available == nil)
        height.observe(height: 660, width: 390)
        height.observe(height: 330, width: 390)
        #expect(height.available == 660)
        height.observe(height: 300, width: 844)
        #expect(height.available == 300)
        height.observe(height: 280, width: 844)
        #expect(height.available == 300)
    }
}
