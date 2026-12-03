import Testing
import VoiceProviders

@Test func smokeLinksCallCore() {
    // F1 (OpenAI-Realtime) is registered as the M5 first voice engine (A3);
    // the M3 typed-as-speech text engine joins it (issue #13); the F2 pure HTTP
    // engine (STT + chat + TTS) completes the set (issue #18).
    #expect(VoiceProviders.availableProviderIDs == [
        "f1-realtime", "t1-text-foreground", "f2-http",
    ])
    #expect(VoiceProviders.smoke().contains("call-core"))
}
