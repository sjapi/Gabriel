import CGabriel
import Darwin
import Testing

/// The bundled OpenSSL, curl, nghttp2, ngtcp2 and nghttp3 link into the app but are not exported from it.
/// Apple's private libboringssl, libcurl and libapple_nghttp2 export the same names, and
/// App Review flags them (for example `_OPENSSL_cleanse`, `_BIO_s_socket`) as non-public symbols.
@Suite struct SymbolTests {
    /// The file of the image that exports `symbol`, searching from `handle`.
    private func exporter(of symbol: String, from handle: UnsafeMutableRawPointer?) -> String? {
        guard let address = dlsym(handle, symbol) else { return nil }
        var info = Dl_info()
        guard dladdr(address, &info) != 0, let file = info.dli_fname else { return nil }
        return String(cString: file)
    }

    /// The test binary, which links Gabriel and its libraries statically like an app does.
    private func ourImage() throws -> (path: String, handle: UnsafeMutableRawPointer) {
        let path = try #require(exporter(of: "gab_client_create", from: UnsafeMutableRawPointer(bitPattern: -2))) // RTLD_DEFAULT
        return (path, try #require(dlopen(path, RTLD_NOLOAD | RTLD_LAZY)))
    }

    @Test func gabrielAPIIsExported() throws {
        let image = try ourImage()
        #expect(exporter(of: "gab_version", from: image.handle) == image.path)
    }

    @Test(arguments: ["OPENSSL_cleanse", "BIO_s_socket", "SSL_new", "EVP_sha256",
                      "curl_easy_init", "curl_multi_perform", "nghttp2_session_client_new",
                      "ngtcp2_conn_client_new_versioned", "nghttp3_conn_client_new"])
    func bundledLibrariesAreNotExported(symbol: String) throws {
        let image = try ourImage()
        #expect(exporter(of: symbol, from: image.handle) != image.path)
    }
}
