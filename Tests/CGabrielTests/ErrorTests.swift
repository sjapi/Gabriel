import CGabriel
import Foundation
import Testing

@Suite struct ErrorTests {
    let server = TestServer()
    let client = Client()

    @Test func timeoutFailsFast() {
        let started = Date()
        let r = client.fetch(server.url("/delay/3000"), timeout: 0.3)
        #expect(r.error == GAB_ERR_TIMEOUT)
        #expect(Date().timeIntervalSince(started) < 2)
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
        let r = client.fetch("http://does-not-exist.invalid/")
        #expect(r.error == GAB_ERR_RESOLVE)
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
