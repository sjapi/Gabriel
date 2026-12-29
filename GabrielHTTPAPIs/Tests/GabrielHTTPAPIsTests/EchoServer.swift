import Foundation

/// A small HTTP/1.1 server on 127.0.0.1 for what the proposal's test server does not do: it
/// takes request bodies of any size, chunked or not, with trailers.
///
///   /echo       200, the request body; X-Trailers: the request trailers, as "name: value; ..."
///   /307        307 to /echo, after reading the body
///   /early-307  307 to /echo, before the body ends: when `answer` is signalled
///   /early-200  200 "early" at once, then reads until the client closes
///   /drop       closes the connection once the request head is read
final class EchoServer: @unchecked Sendable {
    let port: Int
    let answer = DispatchSemaphore(value: 0)
    private let listener: Int32

    init() {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(listener, $0, length)
                _ = listen(listener, 16)
                _ = getsockname(listener, $0, &length)
            }
        }
        self.listener = listener
        port = Int(UInt16(bigEndian: addr.sin_port))
        Thread.detachNewThread { [listener, answer] in
            while case let fd = accept(listener, nil, nil), fd >= 0 {
                Thread.detachNewThread { Connection(fd, answer).serve() }
            }
        }
    }

    deinit {
        shutdown(listener, SHUT_RDWR)
        close(listener)
    }

    private final class Connection {
        let fd: Int32
        let answer: DispatchSemaphore
        var input: [UInt8] = []

        init(_ fd: Int32, _ answer: DispatchSemaphore) {
            self.fd = fd
            self.answer = answer
        }

        func serve() {
            defer { close(fd) }
            while let head = line(until: [13, 10, 13, 10]) {
                let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
                let path = lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let headers = Dictionary(lines.dropFirst().compactMap { line -> (String, String)? in
                    guard let colon = line.firstIndex(of: ":") else { return nil }
                    return (line[..<colon].lowercased(), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
                }, uniquingKeysWith: { $1 })
                if path == "/drop" { return }   // closes without reading the body
                if path == "/early-200" {
                    _ = respond(Array("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nearly".utf8))
                    while fill() {}
                    return
                }
                if path == "/early-307" {
                    answer.wait()
                    _ = respond(Array("HTTP/1.1 307 Temporary Redirect\r\nLocation: /echo\r\nContent-Length: 0\r\n\r\n".utf8))
                    while fill() {}
                    return
                }
                var body: [UInt8] = []
                var trailers: [String] = []
                if headers["transfer-encoding"] == "chunked" {
                    while let size = line(until: [13, 10]).flatMap({ Int(String(decoding: $0, as: UTF8.self), radix: 16) }), size > 0 {
                        guard let chunk = take(size + 2) else { return }
                        body += chunk.dropLast(2)
                    }
                    while let trailer = line(until: [13, 10]), !trailer.isEmpty {
                        trailers.append(String(decoding: trailer, as: UTF8.self))
                    }
                } else if let length = headers["content-length"].flatMap({ Int($0) }) {
                    guard let bytes = take(length) else { return }
                    body = bytes
                }
                let response: [UInt8] = switch path {
                case "/307": Array("HTTP/1.1 307 Temporary Redirect\r\nLocation: /echo\r\nContent-Length: 0\r\n\r\n".utf8)
                case "/echo":
                    Array("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nX-Trailers: \(trailers.joined(separator: "; "))\r\n\r\n".utf8) + body
                default: Array("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8)
                }
                guard respond(response) else { return }
            }
        }

        private func respond(_ bytes: [UInt8]) -> Bool {
            bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) } == bytes.count
        }

        /// The bytes up to `end`, which is consumed too; nil when the peer closed.
        private func line(until end: [UInt8]) -> [UInt8]? {
            while true {
                if let range = input.firstRange(of: end) {
                    defer { input.removeSubrange(..<range.upperBound) }
                    return Array(input[..<range.lowerBound])
                }
                guard fill() else { return nil }
            }
        }

        private func take(_ count: Int) -> [UInt8]? {
            while input.count < count {
                guard fill() else { return nil }
            }
            defer { input.removeFirst(count) }
            return Array(input.prefix(count))
        }

        private func fill() -> Bool {
            var buffer = [UInt8](repeating: 0, count: 65536)
            let n = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            guard n > 0 else { return false }
            input += buffer.prefix(n)
            return true
        }
    }
}
