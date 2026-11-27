import Testing
@testable import OrbitSlimCore

@Suite struct BonjourTests {
    @Test func parsesBrowseOutput() {
        let output = """
        Browsing for _adb-tls-pairing._tcp.local.
        DATE: ---Sat 28 Nov 2026---
         6:20:18.992  ...STARTING...
        Timestamp     A/R    Flags  if Domain               Service Type         Instance Name
         6:20:18.993  Add        3  15 local.               _adb-tls-pairing._tcp. orbitslim-k3m9x2pq
         6:20:19.100  Rmv        1  15 local.               _adb-tls-pairing._tcp. old-one
         6:20:19.200  Add        2  15 local.               _adb-tls-pairing._tcp. Studio Pair 2
        """
        #expect(Bonjour.parseBrowse(output, type: "_adb-tls-pairing._tcp") == ["orbitslim-k3m9x2pq", "Studio Pair 2"])
    }

    @Test func parsesResolveOutput() {
        let output = """
        Lookup adb-10DE-L8cGcA._adb-tls-connect._tcp.local.
         6:20:21.012  adb-10DE-L8cGcA._adb-tls-connect._tcp.local. can be reached at Android.local.:39299 (interface 15)
         api=36.0 name=I2219 v=1
        """
        let resolved = Bonjour.parseResolve(output)
        #expect(resolved?.host == "Android.local")
        #expect(resolved?.port == 39299)
        #expect(Bonjour.parseResolve("nothing yet") == nil)
    }

    @Test func parsesIPv4Address() {
        let output = """
        Timestamp     A/R  Flags         IF  Hostname          Address          TTL
         6:20:23.029  Add  40000002      15  Android.local.    192.168.0.101    120
        """
        #expect(Bonjour.parseAddress(output) == "192.168.0.101")
        #expect(Bonjour.parseAddress("Timestamp A/R") == nil)
    }
}
