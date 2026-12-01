import Foundation

enum LoopPaths {
    static let support = URL.applicationSupportDirectory
        .appending(path: "Lit Local Loop", directoryHint: .isDirectory)
    static let visionRuntime = support.appending(path: "Python/Vision", directoryHint: .isDirectory)

    static func executable(in candidates: [String]) -> URL? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(filePath: $0) }
    }

    static func openLog(_ url: URL) throws -> FileHandle {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try Data().write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return try FileHandle(forWritingTo: url)
    }
}
