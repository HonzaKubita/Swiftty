import Foundation
import Testing
@testable import Swiftty

@Suite struct ForwardTests {
    @Test func theServerItselfIsOnePlaceWhateverALinkCallsIt() {
        for link in ["http://localhost:3000/", "http://127.0.0.1:3000/x", "http://[::1]:3000", "http://0.0.0.0:3000/", "http://[::]:3000/"] {
            let url = URL(string: link)!
            #expect(PortForward.isLoopback(url), "\(link)")
            #expect(PortForward.target(of: url)?.host == "localhost", "\(link)")
            #expect(PortForward.target(of: url)?.port == 3000, "\(link)")
        }
        #expect(!PortForward.isLoopback(URL(string: "http://example.com/")!))
    }

    @Test func aLinkWithoutAPortGoesToItsSchemesOwn() {
        #expect(PortForward.target(of: URL(string: "http://10.0.0.5/admin")!)?.port == 80)
        #expect(PortForward.target(of: URL(string: "https://localhost/")!)?.port == 443)
    }

    /// The browser would be shown a certificate for another name than the one it asked for.
    @Test func anHTTPSLinkToAnotherMachineIsNotForwarded() {
        #expect(PortForward.target(of: URL(string: "https://internal.example.com/")!) == nil)
        #expect(PortForward.target(of: URL(string: "https://localhost:8443/")!)?.port == 8443)
        #expect(PortForward.target(of: URL(string: "http://internal.example.com:8080/")!)?.host == "internal.example.com")
    }
}
