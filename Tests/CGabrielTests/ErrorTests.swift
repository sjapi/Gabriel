import CGabriel
import Foundation
import Testing

@Suite struct ErrorTests {
    let server = TestServer()
    let client = Client()

    @Test func timeoutFailsFast() {
        // /hang never answers: only the 0.3 s timeout can end the request (fetch waits 15 s)
        let r = client.fetch(server.url("/hang"), timeout: 0.3)
        #expect(r.error == GAB_ERR_TIMEOUT)
        #expect(!r.message.isEmpty)
    }

    @Test func refusedConnection() {
        var url = ""
        do { url = TestServer().url("/get") } // the server stops, its port now refuses connections
        let r = client.fetch(url)
        #expect(r.error == GAB_ERR_CONNECT)
        #expect(r.events == ["complete"])
    }

    @Test func unresolvableHost() {
        // curl refuses to resolve .onion names (RFC 7686) without asking DNS, so this
        // checks the mapping of a resolve failure without depending on the machine's DNS
        let r = client.fetch("http://does-not-exist.onion/")
        #expect(r.error == GAB_ERR_RESOLVE, "\(r.message)")
    }

    @Test func truncatedBodyIsAReceiveError() {
        let r = client.fetch(server.url("/truncate"))
        #expect(r.error == GAB_ERR_RECEIVE, "\(r.message)")
        #expect(r.status == 200)
        #expect(r.text == "0123456789")
    }

    @Test func closeWithoutAReplyIsAReceiveError() {
        let r = client.fetch(server.url("/empty"))
        #expect(r.error == GAB_ERR_RECEIVE, "\(r.message)")
        #expect(r.events == ["complete"])
    }

    @Test func replyThatIsNotHTTPIsAProtocolError() {
        let r = client.fetch(server.url("/garbage"))
        #expect(r.error == GAB_ERR_PROTOCOL, "\(r.message)")
    }

    @Test func connectionClosedWhileIdleIsReplacedTransparently() {
        #expect(client.fetch(server.url("/drop")).error == GAB_OK)
        usleep(50_000)   // the server has closed the pooled connection
        let r = client.fetch(server.url("/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.text == "GET /get")
        #expect(server.connections == 2)
    }

    @Test func errorNamesAreReadable() {
        #expect(String(cString: gab_error_name(GAB_OK)) == "ok")
        #expect(String(cString: gab_error_name(GAB_ERR_TIMEOUT)) == "timeout")
        #expect(String(cString: gab_error_name(GAB_ERR_TLS)) == "tls")
        #expect(String(cString: gab_error_name(gab_error(rawValue: 999))) == "unknown")
    }

    @Test func invalidRequestsAreRejectedWithoutCallbacks() {
        let r = Recorder()
        var callbacks = r.callbacks
        var request = gab_request_make("GET", nil)
        #expect(gab_client_start(client.raw, &request, &callbacks) == 0)
        for bad in ["", "ftp://example.com/file", "not a url"] {
            bad.withCString { url in
                request = gab_request_make("GET", url)
                #expect(gab_client_start(client.raw, &request, &callbacks) == 0)
            }
        }
        server.url("/get").withCString { url in
            request = gab_request_make("GET", url)
            #expect(gab_client_start(nil, &request, &callbacks) == 0)
            #expect(gab_client_start(client.raw, nil, &callbacks) == 0)
            #expect(gab_client_start(client.raw, &request, nil) == 0)
        }
        usleep(50_000)
        #expect(r.completions == 0)
    }

    @Test func requestDefaults() {
        let request = gab_request_make(nil, nil)
        #expect(request.method == nil || String(cString: request.method) == "GET")
        #expect(request.timeout == 60)
        #expect(request.max_redirects == 10)
        let config = gab_config_default()
        #expect(config.connect_timeout == 15)
        #expect(config.max_connections_per_host == 6)
        #expect(config.ca_file == nil)
    }

    @Test func versionNamesTheStack() {
        let version = String(cString: gab_version())
        #expect(version.hasPrefix("Gabriel/"))
        #expect(version.contains("libcurl/"))
        #expect(version.contains("OpenSSL/"))
    }
}
