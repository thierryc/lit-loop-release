import Darwin
import Foundation

enum ModelDownloads {
    static let root = LoopPaths.support.appending(path: "Models", directoryHint: .isDirectory)

    struct Receipt: Codable {
        let owner: UUID
        let id: UUID
        let catalogID: String
    }

    private static let receiptName = ".lit-local-loop-install.json"

    // The folder rename commits this receipt with the weights. If the app exits before
    // saving preferences, the next scan can recover the same ID and ownership.
    static func recovered(in roots: [URL], owner: UUID, registered: Set<URL>) -> [LocalModel] {
        var result = [LocalModel]()
        for root in Set(roots) {
            guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
                  let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey],
                                                                             options: .skipsHiddenFiles) else { continue }
            for entry in entries {
                guard let id = UUID(uuidString: entry.lastPathComponent), !registered.contains(entry.resolvingSymlinksInPath()),
                      (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                      let data = try? Data(contentsOf: entry.appending(path: receiptName)),
                      let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
                      receipt.owner == owner, receipt.id == id,
                      let model = try? LocalModel(file: entry, catalogID: receipt.catalogID, id: id, ownsFiles: true) else { continue }
                result.append(model)
            }
        }
        return result
    }

    static func install(
        _ model: CatalogModel, root: URL = Self.root, owner: UUID? = nil, id: UUID = UUID(),
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> LocalModel {
        let manager = FileManager.default
        if (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw LoopError("The managed downloads folder must be a directory on the selected volume.")
        }
        if !manager.fileExists(atPath: root.path) {
            // Only the original Application Support root can be created recursively.
            try manager.createDirectory(at: root, withIntermediateDirectories: root == Self.root)
        }
        guard !model.files.isEmpty else { throw LoopError("The catalog entry has no model file.") }
        if let available = DownloadArtifact.availableBytes(at: root),
           available < model.requiredDiskBytes {
            throw LoopError("Free up at least \(model.size) plus 500 MB on the model volume, then try again.")
        }
        let staging = root.appending(path: ".download-\(UUID().uuidString)", directoryHint: .isDirectory)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }
        guard let lease = lockStaging(staging) else { throw LoopError("Could not reserve the model download folder.") }
        defer { close(lease) }
        try Data().write(to: staging.appending(path: ".lit-local-loop-download"))

        var completedBytes: Int64 = 0
        for file in model.files {
            let completed = completedBytes
            let destination = staging.appending(path: file.name)
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await model.artifact(for: file).fetch(to: destination) { fraction in
                let bytes = Double(completed) + fraction * Double(file.bytes)
                progress(bytes / Double(model.downloadBytes))
            }
            completedBytes += file.bytes
        }
        try Task.checkCancellation()
        _ = try LocalModel(file: staging)
        if let owner {
            let receipt = Receipt(owner: owner, id: id, catalogID: model.id)
            try JSONEncoder().encode(receipt).write(to: staging.appending(path: receiptName), options: .atomic)
        }
        let destination = root.appending(path: id.uuidString, directoryHint: .isDirectory)
        try manager.moveItem(at: staging, to: destination)
        return try LocalModel(file: destination, catalogID: model.id, id: id, ownsFiles: true)
    }

    // The directory lock survives a rename and macOS releases it if the download process exits.
    static func lockStaging(_ folder: URL) -> Int32? {
        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    static func trash(_ model: LocalModel, managedRoots: [URL] = [Self.root]) throws {
        let directory = model.file.standardizedFileURL
        guard model.isManaged, UUID(uuidString: directory.lastPathComponent) != nil,
              (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
              managedRoots.contains(where: { directory.resolvingSymlinksInPath().deletingLastPathComponent() == $0.resolvingSymlinksInPath() }) else {
            throw LoopError("This model is outside the app’s managed library.")
        }
        guard model.isAvailable else { throw LoopError("Reconnect the volume containing this model before removing it.") }
        try FileManager.default.trashItem(at: directory, resultingItemURL: nil)
    }
}
