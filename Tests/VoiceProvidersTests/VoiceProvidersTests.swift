import Testing
import VoiceProviders

@Test func smokeLinksCallCore() {
    // F1 (OpenAI-Realtime) is registered as the M5 first voice engine (A3);
    // the M3 typed-as-speech text engine joins it (issue #13).
    #expect(VoiceProviders.availableProviderIDs == ["f1-realtime", "t1-text-foreground"])
    #expect(VoiceProviders.smoke().contains("call-core"))
}
