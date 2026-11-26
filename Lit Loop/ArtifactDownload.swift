import CryptoKit
import Foundation

struct DownloadArtifact: Sendable {
    let url: URL
    let bytes: Int64
    enum Checksum: Equatable, Sendable {
        case sha256(String)
        case gitBlob(String)
    }
    let checksum: Checksum

    var size: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    func fetch(
        to destination: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let (events, continuation) = AsyncThrowingStream<Double, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        try Data().write(to: destination, options: .withoutOverwriting)
        let delegate = try DownloadWriter(destination: destination, bytes: bytes, digest: checksum, events: continuation)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: url)
        continuation.onTermination = { _ in task.cancel() }
        defer { session.invalidateAndCancel() }

        task.resume()
        for try await fraction in events {
            progress(fraction)
        }
        try Task.checkCancellation()
        progress(1)
    }

    static func availableBytes(at directory: URL) -> Int64? {
        let values = try? directory.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey
        ])
        // Some external volumes report zero for the optional important-usage estimate
        // even when their ordinary free capacity is available.
        if let estimate = values?.volumeAvailableCapacityForImportantUsage, estimate > 0 { return estimate }
        return values?.volumeAvailableCapacity.map(Int64.init) ?? values?.volumeAvailableCapacityForImportantUsage
    }
}

struct ArtifactDigest {
    private let expected: DownloadArtifact.Checksum
    private var sha256 = SHA256()
    private var gitBlob = Insecure.SHA1()

    init(_ expected: DownloadArtifact.Checksum, bytes: Int64) {
        self.expected = expected
        if case .gitBlob = expected {
            gitBlob.update(data: Data(("blob " + String(bytes) + "\0").utf8))
        }
    }

    mutating func update(_ data: Data) {
        switch expected {
        case .sha256: sha256.update(data: data)
        case .gitBlob: gitBlob.update(data: data)
        }
    }

    func matches() -> Bool {
        switch expected {
        case .sha256(let hash): sha256.finalize().map { String(format: "%02x", $0) }.joined() == hash
        case .gitBlob(let hash): gitBlob.finalize().map { String(format: "%02x", $0) }.joined() == hash
        }
    }

    static func verifies(_ file: CatalogModel.File, at url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = ArtifactDigest(file.checksum, bytes: file.bytes)
        var remaining = file.bytes
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty else { break }
            remaining -= Int64(chunk.count)
            guard remaining >= 0 else { return false }
            digest.update(chunk)
        }
        return remaining == 0 && digest.matches()
    }
}

/// URLSession delivers these methods on its serial delegate queue. Write and hash each
/// chunk there so a multi-gigabyte install never needs temporary space on the startup disk.
private final class DownloadWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let output: FileHandle
    private let expectedBytes: Int64
    private var digest: ArtifactDigest
    private let events: AsyncThrowingStream<Double, Error>.Continuation
    private var written: Int64 = 0
    private var failure: Error?

    init(destination: URL, bytes: Int64, digest: DownloadArtifact.Checksum,
         events: AsyncThrowingStream<Double, Error>.Continuation) throws {
        self.output = try FileHandle(forWritingTo: destination)
        self.expectedBytes = bytes
        self.digest = ArtifactDigest(digest, bytes: bytes)
        self.events = events
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode.description ?? "unknown"
            failure = LoopError("The model download returned HTTP " + status + ".")
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard Int64(data.count) <= expectedBytes - written else {
                throw LoopError("The download is larger than the pinned model file.")
            }
            try output.write(contentsOf: data)
            digest.update(data)
            written += Int64(data.count)
            events.yield(min(0.999, Double(written) / Double(max(1, expectedBytes))))
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        do {
            try output.close()
            if let error = failure ?? error { throw error }
            guard written == expectedBytes else { throw LoopError("The download size did not match the catalog.") }
            guard digest.matches() else { throw LoopError("The downloaded file failed checksum verification.") }
            events.finish()
        } catch {
            events.finish(throwing: error)
        }
    }
}
