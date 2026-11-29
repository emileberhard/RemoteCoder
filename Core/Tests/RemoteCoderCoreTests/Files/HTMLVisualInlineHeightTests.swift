import Testing
@testable import RemoteCoderCore

struct HTMLVisualInlineHeightTests {
    @Test func fitsOnlyWithinTheComfortableShareOfTheTranscript() {
        #expect(HTMLVisualInlineHeight.fits(500, transcriptHeight: 600))
        #expect(!HTMLVisualInlineHeight.fits(520, transcriptHeight: 600))
    }

    @Test func keyboardShrinkKeepsTheLargestHeightUntilTheWidthChanges() {
        var height = HTMLVisualTranscriptHeight()
        height.observe(width: 390)
        height.observe(height: 0)
        #expect(height.available == nil)
        height.observe(height: 660)
        height.observe(height: 330)
        #expect(height.available == 660)
        height.observe(width: 390)
        #expect(height.available == 660)
        height.observe(width: 844)
        #expect(height.available == 330)
        height.observe(height: 300)
        #expect(height.available == 330)
    }
}
