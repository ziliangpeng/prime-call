import Testing
import VoiceProviders

@Test func smokeLinksCallCore() {
    // F1 (OpenAI-Realtime) is registered as the M5 first voice engine (A3).
    #expect(VoiceProviders.availableProviderIDs == ["f1-realtime"])
    #expect(VoiceProviders.smoke().contains("call-core"))
}
