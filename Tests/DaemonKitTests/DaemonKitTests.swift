import Testing
import DaemonKit

@Test func smokeLinksCallCore() {
    #expect(DaemonKit.protocolVersion == 7)
    #expect(DaemonKit.smoke().contains("call-core"))
}
