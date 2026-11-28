import Foundation

struct HuggingFaceModelLink {
    static let browseURL = URL(string: "https://huggingface.co/models?library=mlx&sort=downloads")!
    let repository: String
    let revision: String?

    init(_ input: String) throws {
        let invalid = LoopError("Paste a Hugging Face model page or its Files and versions link.")
        guard let url = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", url.host?.lowercased() == "huggingface.co",
              url.user == nil, url.password == nil, url.port == nil else { throw invalid }
        let parts = url.percentEncodedPath.split(separator: "/").map(String.init)
        guard parts.count == 2 || (parts.count == 4 && parts[2] == "tree"),
              !["models", "datasets", "spaces", "collections", "api"].contains(parts[0]),
              parts.allSatisfy(Self.validComponent) else { throw invalid }
        repository = parts.prefix(2).joined(separator: "/")
        revision = parts.count == 4 ? parts[3] : nil
    }

    private static func validComponent(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix(".") && value.utf8.count <= 255 &&
        value.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) ||
            (48...57).contains($0) || [45, 46, 95].contains($0) }
    }

    func resolve() async throws -> CatalogModel {
        if let curated = CatalogModel.all.first(where: {
            $0.repository.caseInsensitiveCompare(repository) == .orderedSame &&
            (revision == nil || revision == "main" || revision == $0.revision)
        }) { return curated }

        var endpoint = URL(string: "https://huggingface.co/api/models")!.appending(path: repository)
        if let revision { endpoint.append(path: "revision/" + revision) }
        endpoint.append(queryItems: [URLQueryItem(name: "blobs", value: "true")])
        let (data, response) = try await URLSession.shared.data(from: endpoint)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw LoopError("Couldn’t read this repository. Check the link and choose a publicly accessible model.")
        }
        return try manifest(from: data)
    }

    func manifest(from data: Data) throws -> CatalogModel {
        struct Metadata: Decodable {
            struct File: Decodable {
                struct LFS: Decodable { let sha256: String }
                let rfilename: String
                let size: Int64?
                let blobId: String?
                let lfs: LFS?
            }
            let id: String
            let sha: String
            let library_name: String?
            let tags: [String]?
            let siblings: [File]
        }
        let meta = try JSONDecoder().decode(Metadata.self, from: data)
        func isDigest(_ value: String, length: Int) -> Bool {
            value.count == length && value.allSatisfy { $0.isASCII && $0.isHexDigit }
        }
        guard meta.id.caseInsensitiveCompare(repository) == .orderedSame, isDigest(meta.sha, length: 40),
              meta.library_name == "mlx" || meta.tags?.contains("mlx") == true else {
            throw LoopError("Choose a model repository tagged MLX on Hugging Face.")
        }

        if let revision, isDigest(revision, length: 40), revision.caseInsensitiveCompare(meta.sha) != .orderedSame {
            throw LoopError("Hugging Face returned a different revision from the one in the link.")
        }

        var files = [CatalogModel.File]()
        var names = Set<String>()
        var total: Int64 = 0
        for entry in meta.siblings {
            let path = entry.rfilename
            let parts = path.components(separatedBy: "/")
            // Import the root snapshot. Other subfolders may contain separate conversions.
            let auxiliary = parts.count == 2 && (parts[0] == "chat_templates" ||
                (parts[0].first?.isNumber == true && parts[1] == "config.json"))
            guard parts.count == 1 || auxiliary else { continue }
            let ext = (path as NSString).pathExtension.lowercased()
            guard ["json", "safetensors", "jinja", "model", "tiktoken", "txt"].contains(ext) else { continue }
            guard parts.allSatisfy(Self.validComponent), names.insert(path.lowercased()).inserted,
                  let size = entry.size, size >= 0, size <= Int64.max - 500_000_000 - total else {
                throw LoopError("The repository has invalid model file metadata.")
            }
            total += size
            if let lfs = entry.lfs, isDigest(lfs.sha256, length: 64) {
                files.append(.init(path, size, lfs.sha256.lowercased()))
            } else if entry.lfs == nil, let blob = entry.blobId, isDigest(blob, length: 40) {
                files.append(.init(path, size, checksum: .gitBlob(blob.lowercased())))
            } else { throw LoopError("Hugging Face did not supply a checksum for “" + path + "”.") }
        }
        guard names.contains("config.json"), names.contains("tokenizer.json"),
              files.contains(where: { $0.name.hasSuffix(".safetensors") && $0.bytes > 0 }) else {
            throw LoopError("Lit Loop needs config.json, tokenizer.json, and safetensors weights at the top of the repository.")
        }
        return CatalogModel(id: "hf:" + meta.id + "@" + meta.sha, name: meta.id, categories: [],
                            variant: "MLX", purpose: "", repository: meta.id, revision: meta.sha,
                            files: files, estimatedAt4K: nil, estimatedAt8K: nil)
    }
}
