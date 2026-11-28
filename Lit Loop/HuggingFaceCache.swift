import Foundation

enum HuggingFaceCache {
    static func hubDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        func directory(_ variable: String) -> URL? {
            guard let path = environment[variable], !path.isEmpty else { return nil }
            return URL(filePath: (path as NSString).expandingTildeInPath, directoryHint: .isDirectory)
        }
        if let hub = directory("HF_HUB_CACHE") ?? directory("HUGGINGFACE_HUB_CACHE") { return hub }
        if let home = directory("HF_HOME") { return home.appending(path: "hub") }
        let cache = directory("XDG_CACHE_HOME") ?? URL.homeDirectory.appending(path: ".cache")
        return cache.appending(path: "huggingface/hub")
    }

    static func snapshotDirectory(_ model: CatalogModel, hub: URL) -> URL {
        let repo = "models--" + model.repository.replacingOccurrences(of: "/", with: "--")
        return hub.resolvingSymlinksInPath().appending(path: repo + "/snapshots/" + model.revision, directoryHint: .isDirectory)
    }

    // Probe exact paths only. A cache hit never needs a writable cache or download volume.
    @concurrent
    static func verifiedModel(_ model: CatalogModel, hub: URL, modelsFolder: URL?) async throws -> LocalModel? {
        let repoName = "models--" + model.repository.replacingOccurrences(of: "/", with: "--")
        var hubs = [hub]
        if let modelsFolder {
            if modelsFolder.lastPathComponent == repoName { hubs.append(modelsFolder.deletingLastPathComponent()) }
            else { hubs += [modelsFolder, modelsFolder.appending(path: "hub")] }
        }

        var visited = Set<String>()
        candidate: for root in hubs {
            try Task.checkCancellation()
            let snapshot = snapshotDirectory(model, hub: root)
            let repo = snapshot.deletingLastPathComponent().deletingLastPathComponent()
            guard visited.insert(snapshot.path).inserted,
                  snapshot.resolvingSymlinksInPath().path == snapshot.path,
                  FileManager.default.fileExists(atPath: snapshot.path) else { continue }
            var files: [(CatalogModel.File, URL)] = []
            for file in model.files {
                let target = snapshot.appending(path: file.name).resolvingSymlinksInPath()
                guard allowed(target, snapshot: snapshot, repo: repo),
                      FileManager.default.fileExists(atPath: target.path),
                      let values = try? target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true, let size = values.fileSize, Int64(size) == file.bytes else {
                    continue candidate
                }
                files.append((file, target))
            }
            for (file, target) in files {
                try Task.checkCancellation()
                guard (try? ArtifactDigest.verifies(file, at: target)) == true else {
                    try Task.checkCancellation()
                    continue candidate
                }
            }
            try Task.checkCancellation()
            if let installed = try? LocalModel(file: snapshot, catalogID: model.id, sharedFiles: model.files) {
                return installed
            }
        }
        try Task.checkCancellation()
        return nil
    }

    // The final Xet object is addressed by its Xet hash, which can differ from the
    // SHA-256 in the model manifest. ArtifactDigest checks the file contents independently.
    private static func allowed(_ target: URL, snapshot: URL, repo: URL) -> Bool {
        let parent = target.deletingLastPathComponent()
        if target.path.hasPrefix(snapshot.path + "/") || parent.path == repo.appending(path: "blobs").path {
            return true
        }
        let hash = target.lastPathComponent
        let shared = repo.deletingLastPathComponent().appending(path: "blobs")
        guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              parent.lastPathComponent == String(hash.prefix(2)),
              parent.deletingLastPathComponent().path == shared.path else { return false }
        let marker = shared.appending(path: ".huggingface-shared-blobs")
        guard marker.path == marker.resolvingSymlinksInPath().path,
              let info = try? marker.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, info.fileSize == 2 else { return false }
        return (try? Data(contentsOf: marker)) == Data("1\n".utf8)
    }

    struct Unavailable: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    static func executable(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let path = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map(String.init)
        let python = home + "/Library/Python"
        let versions = (try? fm.contentsOfDirectory(atPath: python)) ?? []
        let directories = path + [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin",
                                  "/Library/Frameworks/Python.framework/Versions/Current/bin"] +
            versions.sorted { $0.localizedStandardCompare($1) == .orderedDescending }.map { python + "/" + $0 + "/bin" }
        return directories.map { URL(filePath: $0).appending(path: "hf") }.first {
            fm.isExecutableFile(atPath: $0.path) && (try? $0.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    private static func checkDestination(_ hub: URL) throws {
        let fm = FileManager.default
        let unavailable = Unavailable(reason: "The Hugging Face cache is unavailable. Reconnect its drive or check folder access.")
        guard !ModelVolumeSnapshot().isDisconnected(hub.resolvingSymlinksInPath(), volumeID: nil) else { throw unavailable }
        var ancestor = hub.standardizedFileURL
        var isDirectory: ObjCBool = false
        while !fm.fileExists(atPath: ancestor.path, isDirectory: &isDirectory) {
            guard ancestor.path != "/", (try? fm.destinationOfSymbolicLink(atPath: ancestor.path)) == nil else {
                throw unavailable
            }
            ancestor.deleteLastPathComponent()
        }
        guard isDirectory.boolValue, fm.isWritableFile(atPath: ancestor.path) else { throw unavailable }
    }

    @concurrent
    static func download(_ model: CatalogModel, hub: URL, executable: URL?) async throws -> LocalModel {
        try Task.checkCancellation()
        guard let executable else {
            throw Unavailable(reason: "The Hugging Face CLI (hf) could not be found. Install it to download into the shared cache.")
        }
        try checkDestination(hub)
        let root = hub.resolvingSymlinksInPath()
        let snapshot = snapshotDirectory(model, hub: root)
        let repo = snapshot.deletingLastPathComponent().deletingLastPathComponent()
        // Avoid passing escaped snapshot or blob-store paths to the writer after a rejected cache hit.
        for directory in [repo, repo.appending(path: "blobs"), snapshot, root.appending(path: "blobs"),
                          root.appending(path: ".locks/" + repo.lastPathComponent)] {
            guard directory.resolvingSymlinksInPath().path == directory.path else {
                throw Unavailable(reason: "The Hugging Face cache contains a redirected storage directory.")
            }
        }
        for file in model.files {
            let entry = snapshot.appending(path: file.name)
            guard allowed(entry.resolvingSymlinksInPath(), snapshot: snapshot, repo: repo) else {
                throw Unavailable(reason: "A file in this snapshot points outside its cache storage.")
            }
        }

        let child = Process()
        child.executableURL = executable
        child.arguments = ["download", "--revision", model.revision, "--cache-dir", hub.path, "--", model.repository] + model.files.map(\.name)
        var environment = ProcessInfo.processInfo.environment
        environment["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do { try child.run() }
        catch { throw Unavailable(reason: "The Hugging Face CLI could not start. Check its installation.") }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .utility).async {
                    child.waitUntilExit()
                    done.resume()
                }
            }
        } onCancel: {
            if child.isRunning { child.terminate() }
        }
        try Task.checkCancellation()
        if child.terminationStatus != 0 {
            try checkDestination(hub)
            throw Unavailable(reason: "Hugging Face download failed (exit \(child.terminationStatus)). Check the connection and available cache space, then retry.")
        }
        guard let installed = try await verifiedModel(model, hub: hub, modelsFolder: nil) else {
            throw Unavailable(reason: "The snapshot is incomplete or its files failed verification. Check the Hub cache before retrying.")
        }
        return installed
    }
}
