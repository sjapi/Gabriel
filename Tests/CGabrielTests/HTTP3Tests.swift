import CGabriel
import Foundation
import GabrielNet
import GabrielTestSupport
import Testing

/// HTTP/3 against the test server's QUIC endpoint (ngtcp2 + nghttp3 in process).
/// The 0.1.0 release zips have no ngtcp2 and nghttp3: with them (GABRIEL_LOCAL_DEPS=0)
/// the suite is skipped.
@Suite(.serialized, .enabled(if: ts_server_http3_supported(), "built without ngtcp2 and nghttp3"))
struct HTTP3Tests {
    let server = TestServer(http3: false)
    let ca = Resources.path("test-ca.pem")

    func client(_ version: gab_http_version = GAB_HTTP_3, pin: String? = nil) -> Client {
        Client(caFile: ca, pin: pin, httpVersion: version)
    }

    // MARK: choosing the version

    @Test func http3Negotiates() {
        let r = client().fetch(server.url("/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 30)
        #expect(r.status == 200)
        #expect(r.text == "GET /get")
        #expect(server.h3Connections == 1)
        #expect(r.metrics.connect > 0 && r.metrics.tls_handshake > 0 && r.metrics.first_byte > 0)
    }

    @Test func automaticStaysOnTCP() {
        let r = client(GAB_HTTP_AUTOMATIC).fetch(server.url("/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 20)
        #expect(server.h3Connections == 0)
    }

    @Test func http1StaysOnTCP() {
        let r = client(GAB_HTTP_1_1).fetch(server.url("/get"))
        #expect(r.httpVersion == 11)
        #expect(server.h3Connections == 0)
    }

    @Test func tls12AtMostStaysOnTCP() {
        let r = client().fetch(server.url("/get"), tls: (GAB_TLS_DEFAULT, GAB_TLS_1_2))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 20)
        #expect(server.h3Connections == 0)
    }

    @Test func plainHTTPUsesHTTP1() {
        let plain = TestServer()
        let r = client().fetch(plain.url("/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 11)
    }

    // MARK: fallback

    @Test func fallsBackToHTTP2WithoutQUIC() {
        let tcpOnly = TestServer(tls: true, http2: true)   // nothing listens on the UDP port
        let r = client().fetch(tcpOnly.url("/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 20)
        #expect(r.metrics.total < 2)
    }

    @Test func fallsBackToHTTP2WhenUDPIsBlocked() {
        let blocked = TestServer(http3: true)              // the UDP port drops every packet
        let r = client().fetch(blocked.url("/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 20)
        #expect(blocked.h3Connections == 0)
        // TCP starts after curl's head start of 100-200 ms for QUIC, not after a timeout
        #expect(r.metrics.total < 2)
        let again = client().fetch(blocked.url("/get"))
        #expect(again.httpVersion == 20)
    }

    @Test func fallsBackToHTTP1() {
        let http1Only = TestServer(tls: true)
        let r = client().fetch(http1Only.url("/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 11)
    }

    // MARK: requests

    @Test func bodiesAndHeaders() {
        let client = client()
        let echo = client.fetch(server.url("/echo"), method: "POST", headers: [("Content-Type", "text/x-test")],
                                body: Data("ping".utf8))
        #expect(echo.httpVersion == 30)
        #expect(echo.text == "ping")
        #expect(echo.header("Content-Type") == ["text/x-test"])
        #expect(echo.metrics.bytes_sent == 4)

        #expect(client.fetch(server.url("/method"), method: "PUT", body: Data()).text == "PUT")
        #expect(client.fetch(server.url("/method"), method: "DELETE").text == "DELETE")
        let sent = client.fetch(server.url("/headers"), headers: [("X-Token", "abc")])
        #expect(sent.text.lowercased().contains("x-token: abc"))

        let out = client.fetch(server.url("/headers-out"))
        #expect(out.header("X-Custom") == ["hello"])
        #expect(out.header("x-multi") == ["a", "b"])
        #expect(client.fetch(server.url("/gzip")).text == String(repeating: "hello gzip ", count: 100))
        let head = client.fetch(server.url("/get"), method: "HEAD")
        #expect(head.status == 200 && head.body.isEmpty)
        #expect(server.h3Connections == 1)
    }

    @Test func redirectsAndStatuses() {
        let client = client()
        let redirected = client.fetch(server.url("/redirect/3"))
        #expect(redirected.httpVersion == 30)
        #expect(redirected.text == "GET /get")
        #expect(redirected.metrics.redirects == 3)
        let missing = client.fetch(server.url("/status/404"))
        #expect(missing.error == GAB_OK && missing.status == 404)
        #expect(client.fetch(server.url("/status/204")).status == 204)
    }

    @Test func largeDownloadPassesFlowControl() {
        // the server's windows are 256 KiB per stream and 1 MiB per connection
        let size = 8 << 20
        let r = client().fetch(server.url("/bytes/\(size)"), timeout: 30)
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 30)
        #expect(r.body == pattern(size))
        #expect(r.metrics.bytes_received == UInt64(size))
    }

    @Test func largeUploadPassesFlowControl() {
        let size = 4 << 20
        let body = pattern(size)
        let r = client().fetch(server.url("/echo"), method: "POST", body: body, timeout: 30)
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 30)
        #expect(r.body == body)
        #expect(r.metrics.bytes_sent == UInt64(size))
    }

    // MARK: one connection, many streams

    @Test func parallelRequestsShareOneConnection() {
        let client = client()
        let recorders = (0..<20).map { i in client.start(server.url("/bytes/\(10_000 + i)")) }
        for (i, r) in recorders.enumerated() {
            #expect(r.wait() && r.error == GAB_OK, "\(r.message)")
            #expect(r.httpVersion == 30)
            #expect(r.body == pattern(10_000 + i))
        }
        #expect(server.h3Connections == 1)
        #expect(recorders.filter { $0.metrics.reused_connection }.count == 19)
    }

    @Test func pausedStreamDoesNotHoldUpTheConnection() {
        let client = client()
        let paused = Recorder()
        nonisolated(unsafe) let raw = client.raw
        paused.onResponse = {
            // on_response has no task, and could in theory come before start sets it
            while paused.task == 0 { usleep(100) }
            gab_client_pause_response(raw, paused.task, true)
        }
        client.start(server.url("/bytes/500000"), recorder: paused)
        let deadline = Date().addingTimeInterval(5)
        while paused.events.isEmpty && Date() < deadline { usleep(1000) }   // paused from here on
        let other = client.fetch(server.url("/bytes/1000"))
        #expect(other.error == GAB_OK && other.httpVersion == 30, "\(other.message)")
        #expect(other.body == pattern(1000) && other.metrics.reused_connection)
        #expect(server.h3Connections == 1)
        #expect(paused.body.isEmpty && paused.completions == 0)
        gab_client_pause_response(client.raw, paused.task, false)
        #expect(paused.wait() && paused.error == GAB_OK, "\(paused.message)")
        #expect(paused.httpVersion == 30 && paused.body == pattern(500_000))
    }

    @Test func streamsRunConcurrently() {
        let client = client()
        _ = client.fetch(server.url("/get"))   // open the connection first
        // each answers only once all five are at the server together: no clock involved
        let recorders = (0..<5).map { _ in client.start(server.url("/barrier/5")) }
        for r in recorders {
            #expect(r.wait(30) && r.error == GAB_OK && r.httpVersion == 30, "\(r.message)")
            #expect(r.status == 200, "five requests in flight at once on one connection")
        }
        #expect(server.h3Connections == 1)
    }

    @Test func connectionIsReused() {
        let client = client()
        let first = client.fetch(server.url("/get"))
        let second = client.fetch(server.url("/get"))
        #expect(first.httpVersion == 30 && second.httpVersion == 30)
        #expect(!first.metrics.reused_connection)
        #expect(second.metrics.reused_connection)
        #expect(server.h3Connections == 1)
    }

    @Test func cancellingOneStreamLeavesTheOthers() {
        let client = client()
        _ = client.fetch(server.url("/get"))
        let hanging = client.start(server.url("/hang"), timeout: 30)
        let others = (0..<3).map { _ in client.start(server.url("/delay/200")) }
        usleep(50_000)
        #expect(gab_client_cancel(client.raw, hanging.task))
        #expect(hanging.wait() && hanging.error == GAB_ERR_CANCELLED)
        for r in others { #expect(r.wait() && r.error == GAB_OK && r.text == "ok") }
        let after = client.fetch(server.url("/get"))
        #expect(after.error == GAB_OK && after.metrics.reused_connection)
        #expect(server.h3Connections == 1)
    }

    @Test func timeoutEndsOnlyThatStream() {
        let client = client()
        // open the connection first: a timeout during a slow handshake would end the
        // connection too, and this test is about a stream
        _ = client.fetch(server.url("/get"))
        let slow = client.fetch(server.url("/hang"), timeout: 0.3)
        #expect(slow.error == GAB_ERR_TIMEOUT)
        let after = client.fetch(server.url("/get"))
        #expect(after.error == GAB_OK && after.httpVersion == 30)
        #expect(after.metrics.reused_connection)
        #expect(server.h3Connections == 1)
    }

    @Test func streamResetFailsOnlyThatRequest() {
        let client = client()
        _ = client.fetch(server.url("/get"))
        let other = client.start(server.url("/delay/200"))
        let reset = client.fetch(server.url("/h3/reset"))
        #expect(reset.error == GAB_ERR_PROTOCOL, "\(reset.message)")   // curl: CURLE_HTTP3
        #expect(other.wait() && other.error == GAB_OK)
        #expect(server.h3Connections == 1)
    }

    // MARK: the server closes the connection

    @Test func serverClosingAnIdleConnection() {
        let client = client()
        let r = client.fetch(server.url("/get"))
        #expect(r.error == GAB_OK && r.httpVersion == 30)
        // a request that races the close fails like over TCP
        closeTheIdleConnection(server)
        let next = client.fetch(server.url("/get"))
        #expect(next.error == GAB_OK, "\(next.message)")
        #expect(next.httpVersion == 30)
        #expect(!next.metrics.reused_connection)
        #expect(server.h3Connections == 2)
    }

    /// Has the server close the connection of a request that has completed, and waits
    /// until the CONNECTION_CLOSE is sent. Before reusing an idle connection, curl reads
    /// what arrived on it, so the next request sees the close.
    private func closeTheIdleConnection(_ server: TestServer) {
        server.closeQUICConnections()
        #expect(eventually { server.h3Closed == 1 }, "the server closed the idle connection")
    }

    /// The usual case: the first QUIC attempt of each connection works (QUIC on ::1, the
    /// first address of "localhost").
    @Test func secondConnectionResumesTheTLSSession() {
        let server = TestServer(http3: false, ipv6: true)
        let client = client()
        let first = client.fetch(server.url("/get"))
        #expect(first.error == GAB_OK && first.httpVersion == 30, "\(first.message)")
        closeTheIdleConnection(server)
        let next = client.fetch(server.url("/get"))
        #expect(next.error == GAB_OK && next.httpVersion == 30, "\(next.message)")
        #expect(!next.metrics.reused_connection)
        #expect(server.h3Connections == 2)
        #expect(server.h3Resumed == 1)
    }

    /// The second connection's first QUIC attempt (::1) is refused and its second
    /// (127.0.0.1) works. curl 8.24.0 keeps one TLS ticket per QUIC connection instead
    /// of two, and the refused attempt has taken it, so there is no resumption:
    /// https://github.com/curl/curl/issues/24405, https://github.com/sjapi/Gabriel/issues/36
    /// When curl fixes it, this test reports that the known issue did not happen:
    /// then remove withKnownIssue and close #36.
    @Test func resumesAfterAFailedFirstQUICAttempt() {
        let client = client()
        _ = client.fetch(server.url("/get"))
        closeTheIdleConnection(server)
        let next = client.fetch(server.url("/get"))
        #expect(next.error == GAB_OK && next.httpVersion == 30, "\(next.message)")
        #expect(!next.metrics.reused_connection)
        #expect(server.h3Connections == 2)
        withKnownIssue("curl 8.24.0 keeps one TLS ticket per QUIC connection: curl/curl#24405") {
            #expect(server.h3Resumed == 1)
        }
    }

    @Test func serverClosingMidRequest() {
        let client = client()
        _ = client.fetch(server.url("/get"))
        let waiting = [client.start(server.url("/delay/1000")), client.start(server.url("/delay/1000"))]
        #expect(eventually { server.h3Requests == 3 }, "both requests reached the server")
        server.closeQUICConnections()
        // neither has a response yet: both are sent again on a new connection, whether
        // curl meets the closed connection on a read or on a write (ngtcp2: ERR_DRAINING)
        for r in waiting {
            #expect(r.wait())
            #expect(r.error == GAB_OK, "\(r.message)")
            #expect(r.text == "ok")
        }
        let next = client.fetch(server.url("/get"))
        #expect(next.error == GAB_OK, "\(next.message)")
        #expect(next.httpVersion == 30 && next.metrics.reused_connection)
        #expect(server.h3Connections == 2)
    }

    @Test func requestAnsweredByClosingTheConnectionFails() {
        let client = client()
        _ = client.fetch(server.url("/get"))
        let closed = client.fetch(server.url("/h3/close"))
        // curl sends it once more on a new connection, which the server closes too
        #expect(closed.error == GAB_ERR_RECEIVE, "\(closed.message)")
        #expect(server.h3Connections == 2)
        let next = client.fetch(server.url("/get"))
        #expect(next.error == GAB_OK, "\(next.message)")
        #expect(next.httpVersion == 30)
        #expect(server.h3Connections == 3)
    }

    // MARK: TLS

    @Test func untrustedCertificateFails() {
        let r = Client(httpVersion: GAB_HTTP_3).fetch(server.url("/get"))   // the system store
        #expect(r.error == GAB_ERR_TLS, "\(r.message)")
        #expect(server.h3Connections >= 1, "QUIC was tried")
    }

    @Test func pinnedKeyMatches() {
        let r = client(pin: Resources.pin).fetch(server.url("/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 30)
    }

    @Test func wrongPinFails() {
        let wrong = "sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        let r = client(pin: wrong).fetch(server.url("/get"))
        #expect(r.error == GAB_ERR_TLS, "\(r.message)")
        #expect(server.h3Connections >= 1, "QUIC was tried")
    }

    // With QUIC unanswered (UDP dropped) or refused (nothing on the UDP port), a TLS failure
    // on the TCP attempt is the answer: no wait for the connect timeout, and no "timeout" or
    // "connect" that the Swift layer would retry. The connect timeout is long, so that a
    // stalled CI runner cannot reach it.

    @Test(arguments: [true, false]) func untrustedCertificateOnTCPFailsAtOnce(udpBlocked: Bool) {
        let target = udpBlocked ? TestServer(http3: true) : TestServer(tls: true, http2: true)
        let start = ContinuousClock.now
        let r = Client(connectTimeout: 60, httpVersion: GAB_HTTP_3).fetch(target.url("/get"))   // the system store
        let took = ContinuousClock.now - start
        #expect(r.error == GAB_ERR_TLS, "\(r.message)")
        #expect(took < .seconds(20), "took \(took): waited for the connect timeout")
    }

    // QUIC is refused (ICMP) only after TCP has started, and TCP's TLS handshake is slow:
    // the QUIC failure is reported first, the untrusted certificate or pin after it.
    @Test(arguments: [false, true]) func trustFailureAfterQUICWasRefused(wrongPin: Bool) {
        let target = TestServer(http3: true)   // UDP dropped, then closed
        target.refuseQUIC(afterMilliseconds: 300)
        target.delayTLS(milliseconds: 1500)
        let client = wrongPin
            ? Client(caFile: ca, pin: "sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", connectTimeout: 60, httpVersion: GAB_HTTP_3)
            : Client(connectTimeout: 60, httpVersion: GAB_HTTP_3)   // the system store
        let r = client.fetch(target.url("/get"))
        #expect(r.error == GAB_ERR_TLS, "\(r.message)")
    }

    @Test(arguments: [true, false]) func wrongPinOnTCPFailsAtOnce(udpBlocked: Bool) {
        let target = udpBlocked ? TestServer(http3: true) : TestServer(tls: true, http2: true)
        let wrong = "sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        let start = ContinuousClock.now
        let r = Client(caFile: ca, pin: wrong, connectTimeout: 60, httpVersion: GAB_HTTP_3).fetch(target.url("/get"))
        let took = ContinuousClock.now - start
        #expect(r.error == GAB_ERR_TLS, "\(r.message)")
        #expect(took < .seconds(20), "took \(took): waited for the connect timeout")
    }

    // MARK: other layers

    @Test func webSocketsStayOnHTTP1() {
        let client = client()
        let socket = client.openSocket(server.wsURL("/ws"))
        #expect(socket.waitOpen())
        #expect(socket.httpVersion == 11)
        #expect(client.close(socket))
        #expect(socket.waitClose())
        #expect(server.h3Connections == 0)
    }

    @Test func versionNamesTheQUICLibraries() {
        let version = String(cString: gab_version())
        #expect(version.contains("ngtcp2/"))
        #expect(version.contains("nghttp3/"))
    }

    @Test func swiftConfigurationChoosesHTTP3() async throws {
        let ca = self.ca
        let api = Gabriel { $0.caFile = ca; $0.httpVersion = .http3 }
        let r = try await api.data(for: Gabriel.Request(url: URL(string: server.url("/get"))!))
        #expect(r.httpVersion == 30)
        #expect(String(decoding: r.body, as: UTF8.self) == "GET /get")
    }

    @Test(.enabled(if: liveTestsEnabled, "set GABRIEL_OFFLINE=1 to skip"))
    func realSiteNegotiatesHTTP3() {
        let r = Client(httpVersion: GAB_HTTP_3).fetch("https://cloudflare.com/cdn-cgi/trace", timeout: 20)
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.status == 200)
        #expect(r.httpVersion == 30, "a network that blocks UDP gives 20")
        #expect(r.text.contains("http=http/3"))
    }
}

/// A build without ngtcp2 and nghttp3 (the 0.1.0 release zips, GABRIEL_LOCAL_DEPS=0):
/// GAB_HTTP_3 falls back to GAB_HTTP_AUTOMATIC.
@Suite(.enabled(if: !ts_server_http3_supported(), "built with ngtcp2 and nghttp3"))
struct HTTP3UnavailableTests {
    @Test func http3FallsBackToHTTP2() {
        let server = TestServer(tls: true, http2: true)
        let r = Client(caFile: Resources.path("test-ca.pem"), httpVersion: GAB_HTTP_3).fetch(server.url("/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 20)
        #expect(!String(cString: gab_version()).contains("ngtcp2/"))
    }
}
