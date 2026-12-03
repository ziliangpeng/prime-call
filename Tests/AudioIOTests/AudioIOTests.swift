import Testing
import AudioIO

@Test func smokeLinksCallCore() {
    #expect(AudioIO.pipelineReady, "the M4 production pipeline is implemented")
    #expect(AudioIO.smoke().contains("call-core"))
}
