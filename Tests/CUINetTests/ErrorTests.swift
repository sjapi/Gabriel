import CUINet
import Foundation
import Testing

@Suite struct ErrorTests {
    let server = TestServer()
    let client = Client()

    @Test func timeoutFailsFast() {
        let started = Date()
        let r = client.fetch(server.url("/delay/3000"), timeout: 0.3)
        #expect(r.error == CN_ERR_TIMEOUT)
        #expect(Date().timeIntervalSince(started) < 2)
        #expect(!r.message.isEmpty)
    }

    @Test func refusedConnection() {
        var url = ""
        do { url = TestServer().url("/get") } // the server stops, its port now refuses connections
        let r = client.fetch(url)
        #expect(r.error == CN_ERR_CONNECT)
        #expect(r.events == ["complete"])
    }

    @Test func unresolvableHost() {
        let r = client.fetch("http://does-not-exist.invalid/")
        #expect(r.error == CN_ERR_RESOLVE)
    }

    @Test func errorNamesAreReadable() {
        #expect(String(cString: cn_error_name(CN_OK)) == "ok")
        #expect(String(cString: cn_error_name(CN_ERR_TIMEOUT)) == "timeout")
        #expect(String(cString: cn_error_name(CN_ERR_TLS)) == "tls")
        #expect(String(cString: cn_error_name(cn_error(rawValue: 999))) == "unknown")
    }

    @Test func invalidRequestsAreRejectedWithoutCallbacks() {
        let r = Recorder()
        var callbacks = r.callbacks
        var request = cn_request_make("GET", nil)
        #expect(cn_client_start(client.raw, &request, &callbacks) == 0)
        request = cn_request_make("GET", "")
        #expect(cn_client_start(client.raw, &request, &callbacks) == 0)
        request = cn_request_make("GET", "ftp://example.com/file")
        #expect(cn_client_start(client.raw, &request, &callbacks) == 0)
        request = cn_request_make("GET", "not a url")
        #expect(cn_client_start(client.raw, &request, &callbacks) == 0)
        request = cn_request_make("GET", server.url("/get"))
        #expect(cn_client_start(nil, &request, &callbacks) == 0)
        #expect(cn_client_start(client.raw, nil, &callbacks) == 0)
        #expect(cn_client_start(client.raw, &request, nil) == 0)
        usleep(50_000)
        #expect(r.completions == 0)
    }

    @Test func requestDefaults() {
        let request = cn_request_make(nil, "http://example.com")
        #expect(request.method == nil || String(cString: request.method) == "GET")
        #expect(request.timeout == 60)
        #expect(request.max_redirects == 10)
        let config = cn_config_default()
        #expect(config.connect_timeout == 15)
        #expect(config.max_connections_per_host == 6)
        #expect(config.ca_file == nil)
    }

    @Test func versionNamesTheStack() {
        let version = String(cString: cn_version())
        #expect(version.hasPrefix("CUINet/"))
        #expect(version.contains("libcurl/"))
        #expect(version.contains("OpenSSL/"))
    }
}
