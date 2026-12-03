import Testing
import AudioIO

@Test func smokeLinksCallCore() {
    #expect(!AudioIO.pipelineReady)
    #expect(AudioIO.smoke().contains("call-core"))
}
