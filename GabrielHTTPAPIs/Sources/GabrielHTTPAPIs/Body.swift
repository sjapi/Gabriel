import AsyncStreaming
import BasicContainers
import ContainersPreview
import HTTPAPIs
import HTTPTypes

@available(anyAppleOS 27.0, *)
extension GabrielHTTPClient {
    /// Reads a response body as it arrives. A read waits for bytes and passes all received
    /// since the last read; the last read passes the trailers (nil when there are none) as its
    /// final element, and reads after it pass nothing. While a read keeps the reader waiting,
    /// at most about 256 KiB wait for it: then the response pauses, and over HTTP/2 and HTTP/3
    /// only this request's stream waits.
    public struct Reader: AsyncReader, ~Copyable {
        public typealias ReadElement = UInt8
        public typealias ReadFailure = any Error
        public typealias Buffer = UniqueArray<UInt8>
        public typealias FinalElement = HTTPFields?

        private let transfer: Transfer
        private var buffer = UniqueArray<UInt8>()
        private var ended = false

        init(_ transfer: Transfer) { self.transfer = transfer }

        /// Passes the bytes received since the last read, waiting for some, and the trailers
        /// at the end. Errors of the request come as `.first`, the body's as `.second`.
        public mutating func read<Return: ~Copyable, Failure: Error>(
            body: (inout UniqueArray<UInt8>, consuming HTTPFields??) async throws(Failure) -> Return
        ) async throws(EitherError<any Error, Failure>) -> Return {
            var final: HTTPFields?? = nil
            if !ended {
                do {
                    let (bytes, end, trailers) = try await transfer.read()
                    _ = bytes.withUnsafeBufferPointer { buffer.append(copying: $0) }
                    if end {
                        ended = true
                        final = .some(trailers)
                    }
                } catch {
                    throw .first(error)
                }
            }
            do {
                return try await body(&buffer, final)
            } catch {
                throw .second(error)
            }
        }
    }

    /// Writes a request body, handing each write to curl; a write returns once curl has taken
    /// it, so a producer faster than the network waits (backpressure). A body without
    /// `knownLength` goes out chunked over HTTP/1.1, where trailers can follow it; over
    /// HTTP/2 and HTTP/3 curl cannot send trailers: the request fails when curl read the end
    /// of the body, and the trailers are dropped when it did not (a response that came first,
    /// or a redirect to GET such as a 303).
    ///
    /// When curl sends the body again (a redirect that keeps it, or a request sent again on
    /// a new connection), writes throw and the body's producer runs again from the start:
    /// curl sends a body again only from its start, so a seekable body gets offset 0 too.
    /// The producer must write the same bytes on every run: a write of the old run can be
    /// taken into the new attempt, and the bytes it covered are then skipped.
    public struct Writer: CallerAsyncWriter, ~Copyable {
        public typealias WriteElement = UInt8
        public typealias WriteFailure = any Error
        public typealias FinalElement = HTTPFields?

        private let transfer: Transfer
        private let generation: Int
        private var offset: UInt64

        init(_ transfer: Transfer, generation: Int, offset: UInt64) {
            self.transfer = transfer
            self.generation = generation
            self.offset = offset
        }

        /// Sends the bytes of `buffer`, emptying it.
        public mutating func write<Buffer: RangeReplaceableContainer<UInt8> & ~Copyable>(
            buffer: inout Buffer
        ) async throws(any Error) where Buffer.Element: ~Copyable {
            try await write(Self.take(&buffer))
        }

        private mutating func write(_ bytes: [UInt8]) async throws {
            guard !bytes.isEmpty else { return }
            try await transfer.write(bytes, at: offset, generation: generation)
            offset += UInt64(bytes.count)
        }

        /// Sends the bytes of `buffer`, then ends the body with `finalElement` as its trailers.
        public consuming func finish<Buffer: RangeReplaceableContainer<UInt8> & ~Copyable>(
            buffer: inout Buffer,
            finalElement: consuming HTTPFields?
        ) async throws(any Error) where Buffer.Element: ~Copyable {
            let bytes = Self.take(&buffer), trailers = finalElement
            try transfer.checkEnd(at: offset + UInt64(bytes.count), trailers: trailers, generation: generation)
            try await write(bytes)
            try await transfer.end(at: offset, trailers: trailers, generation: generation)
        }

        private static func take<Buffer: RangeReplaceableContainer<UInt8> & ~Copyable>(_ buffer: inout Buffer) -> [UInt8] {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(buffer.count)
            var consumer = buffer.consumeAll()
            // `while !done` rather than `while true` with `break`: swiftlang/swift#89639
            var done = false
            while !done {
                let span = consumer.drainNext()
                if span.isEmpty {
                    done = true
                } else {
                    span.span.withUnsafeBufferPointer { bytes.append(contentsOf: $0) }
                }
            }
            return bytes
        }
    }
}
