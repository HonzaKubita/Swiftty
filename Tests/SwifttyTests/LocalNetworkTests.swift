import Testing
@testable import Swiftty

/// Where ssh connects, as Swiftty reads it from `ssh -G` to ask the system about it.
struct LocalNetworkTests {
    @Test func theHostAndPortSshConnectsTo() {
        let config = """
        user me
        hostname 192.168.1.250
        port 2222
        proxyjump none
        proxycommand none
        """
        #expect(LocalNetwork.target(inConfig: config) == LocalNetwork.Target(host: "192.168.1.250", port: 2222))
    }

    @Test func aMachineReachedThroughAnotherIsNotAsked() {
        // This Mac connects to the jump host (or runs the proxy command), not to the machine.
        #expect(LocalNetwork.target(inConfig: "hostname 10.0.0.5\nport 22\nproxyjump bastion\n") == nil)
        #expect(LocalNetwork.target(inConfig: "hostname 10.0.0.5\nport 22\nproxycommand nc %h %p\n") == nil)
    }

    @Test func nothingToAskWithoutAHostAndAPort() {
        #expect(LocalNetwork.target(inConfig: "") == nil)
        #expect(LocalNetwork.target(inConfig: "hostname devbox\n") == nil)
        #expect(LocalNetwork.target(inConfig: "hostname devbox\nport none\n") == nil)
    }
}
