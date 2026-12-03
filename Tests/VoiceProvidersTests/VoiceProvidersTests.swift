import Testing
import VoiceProviders

@Test func smokeLinksCallCore() {
    #expect(VoiceProviders.availableProviderIDs.isEmpty)
    #expect(VoiceProviders.smoke().contains("call-core"))
}
