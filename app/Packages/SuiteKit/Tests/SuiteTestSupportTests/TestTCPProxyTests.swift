import Darwin
import Foundation
import SuiteTestSupport
import Testing

@Test("the test proxy forwards both ways, cuts its connections on stop, and can come back on the same port")
func testProxy() throws {
    let echo = TestTCPServer.echo()
    defer { echo.stop() }
    let proxy = TestTCPProxy(to: echo.port)
    let client = LocalSockets.connect(port: proxy.port)
    #expect(client >= 0)
    #expect(LocalSockets.writeAll(client, Array("ping".utf8)))
    #expect(LocalSockets.read(client, count: 4) == Array("ping".utf8))

    proxy.stop()
    #expect(LocalSockets.readsEOF(client))  // the forwarded connection is cut
    close(client)
    #expect(LocalSockets.connect(port: proxy.port, timeoutSeconds: 1) == -1)  // and nothing listens

    let again = TestTCPProxy(to: echo.port, port: proxy.port)
    defer { again.stop() }
    let second = LocalSockets.connect(port: again.port)
    defer { close(second) }
    #expect(again.port == proxy.port && second >= 0)
    #expect(LocalSockets.writeAll(second, Array("pong".utf8)))
    #expect(LocalSockets.read(second, count: 4) == Array("pong".utf8))
}
