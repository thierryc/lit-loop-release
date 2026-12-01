import Darwin
import Foundation

struct MacHardware {
    let memory = ProcessInfo.processInfo.physicalMemory
    let appleSilicon: Bool = {
        var arm64: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &arm64, &size, nil, 0) == 0 && arm64 != 0
    }()

}

struct CatalogModel: Identifiable, Sendable {
    enum Category: String, CaseIterable, Sendable {
        case text = "Text"
        case coding = "Coding"
        case vision = "Vision"
        case audio = "Audio"
        case embedding = "EmbedModel"
        case decision = "Decision Model"
    }

    let id: String
    let name: String
    let categories: Set<Category>
    let variant: String
    let purpose: String
    let repository: String
    let revision: String
    let files: [File]
    // Planning estimates for RAM used by the model and runtime, excluding macOS.
    let estimatedAt4K: UInt64?
    let estimatedAt8K: UInt64?

    struct File: Sendable {
        let name: String
        let bytes: Int64
        let checksum: DownloadArtifact.Checksum

        init(_ name: String, _ bytes: Int64, _ sha256: String) {
            self.init(name, bytes, checksum: .sha256(sha256))
        }

        init(_ name: String, _ bytes: Int64, checksum: DownloadArtifact.Checksum) {
            self.name = name
            self.bytes = bytes
            self.checksum = checksum
        }
    }

    var kind: MLXModelKind {
        if categories.contains(.embedding) { return .embedding }
        if categories.contains(.decision) { return .decision }
        if categories.contains(.audio) { return .audio }
        if categories.contains(.vision) { return .vision }
        return .text
    }

    static let websiteURL = URL(string: "https://thierryc.github.io/lit-loop-site/apple-mlx-models.html")!
    static let recommendedPickerIDs: Set<String> = ["qwen25-05b-mlx", "qwen25-15b-mlx", "qwen25-coder-15b-mlx"]
    var recommendedForPicker: Bool { Self.recommendedPickerIDs.contains(id) }

    static func model(forDownloadURL url: URL) throws -> Self {
        let invalid = LoopError("This link does not identify a supported Lit Loop download.")
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "litloop", components.host == "download",
              components.percentEncodedPath.isEmpty, components.user == nil, components.password == nil,
              components.port == nil, components.fragment == nil,
              let items = components.queryItems, items.count == 2,
              let repository = items.first(where: { $0.name == "repo" })?.value,
              let revision = items.first(where: { $0.name == "revision" })?.value,
              let model = all.first(where: {
                  $0.recommendedForPicker && $0.repository == repository && $0.revision == revision
              }) else { throw invalid }
        return model
    }

    var downloadBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
    var requiredDiskBytes: Int64 { downloadBytes + 500_000_000 }
    var size: String { ByteCountFormatter.string(fromByteCount: downloadBytes, countStyle: .file) }

    var repositoryURL: URL { URL(string: "https://huggingface.co")!.appending(path: repository) }
    var modelCardURL: URL { id == Self.llamaVisionID ? repositoryURL.appending(path: "tree/" + revision) : repositoryURL }
    var researchLicenseURL: URL? {
        guard id == "qwen25-vl-3b-mlx" else { return nil }
        return URL(string: "https://huggingface.co/Qwen/Qwen2.5-VL-3B-Instruct/blob/main/LICENSE")
    }

    static let llamaVisionID = "llama32-vision-11b-mlx"
    static let llamaVisionLicenseURL = URL(string: "https://www.llama.com/llama3_2/license/")!
    static let llamaVisionMinimumMemory: UInt64 = 16 << 30

    var requiresManagedVisionRuntime: Bool { id == Self.llamaVisionID }

    func artifact(for file: File) -> DownloadArtifact {
        let url = repositoryURL.appending(path: "resolve")
            .appending(path: revision).appending(path: file.name)
        return DownloadArtifact(url: url, bytes: file.bytes, checksum: file.checksum)
    }

    func suggestedContext(memory: UInt64, appleSilicon: Bool) -> Int? {
        let gib = 1 << 30 as UInt64
        let reserve = max(3 * gib, memory / 4)
        let budget = memory > reserve ? memory - reserve : 0
        if let estimatedAt8K, appleSilicon && estimatedAt8K * gib <= budget { return 8192 }
        if let estimatedAt4K, estimatedAt4K * gib <= budget { return 4096 }
        return nil
    }

    // These five tokenizer files have identical contents at all three pinned revisions.
    private static let qwen25TokenizerFiles: [File] = [
        .init("added_tokens.json", 605, "58b54bbe36fc752f79a24a271ef66a0a0830054b4dfad94bde757d851968060b"),
        .init("merges.txt", 1671853, "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
        .init("special_tokens_map.json", 613, "76862e765266b85aa9459767e33cbaf13970f327a0e88d1c65846c2ddd3a1ecd"),
        .init("tokenizer.json", 7031673, "a8506e7111b80c6d8635951a02eab0f4e1a8e4e5772da83846579e97b16f61bf"),
        .init("vocab.json", 2776833, "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910")
    ]

    static let llamaVision = Self(id: llamaVisionID, name: "Llama 3.2 Vision 11B Instruct", categories: [.vision], variant: "4-bit",
              purpose: "Classify and describe local images",
              repository: "mlx-community/Llama-3.2-11B-Vision-Instruct-4bit", revision: "82f31be9840fa0d4c7e99257fe2e28b59a46df97",
              files: [
                  .init("config.json", 6184, "91903c927d3609aaa0b49c803c83185a35f4acab95130203b1b8eac02761b4b3"),
                  .init("chat_template.json", 558, "7ac8a82e56f82b4fd6ccec16cb6a222b1d9434d5f8edcf09554a23dbe9f427c9"),
                  .init("model-00001-of-00002.safetensors", 5349710085, "15c251bc77860ca2c4b61a73e86960a803e69f32b7a2ddf81f6046e9ad1e1841"),
                  .init("model-00002-of-00002.safetensors", 657728351, "681031d989d5e62b06a1db29fcb65540760cae006062254a68c67554cfb81de8"),
                  .init("model.safetensors.index.json", 200270, "425601b5bc80848d3b1ba93142774183be78ccd0d64fcda5091d5733a9bf5ee5"),
                  .init("preprocessor_config.json", 477, "5c6713b0e6bd4fd45fb3048615ca5446d30053986af73c7620d4103f91eb4784"),
                  .init("special_tokens_map.json", 454, "94e708c3f5e64acf85bbe5ad01467a1248faadb73e83b41793087ecced586e8f"),
                  .init("tokenizer.json", 17208880, "47be6519609d58a5f29b3497045b8a2798d0d0978955ea90a893ad80e2ecdd4d"),
                  .init("tokenizer_config.json", 55884, "76ac89cdd99a36446ea7984deeab8c82fbd82e80f4aeeb33725e747a17846e23")
              ], estimatedAt4K: 10, estimatedAt8K: 12)

    static let all: [Self] = [
        .init(id: "qwen25-05b-mlx", name: "Qwen2.5 0.5B", categories: [.text], variant: "4-bit",
              purpose: "Small download for quick local prompts",
              repository: "mlx-community/Qwen2.5-0.5B-Instruct-4bit", revision: "a5339a4131f135d0fdc6a5c8b5bbed2753bbe0f3",
              files: qwen25TokenizerFiles + [
                  .init("config.json", 783, "b045e57ea90b8f1b35f89f954b176a5c1faa02bd0af2c89bcec191239d66cef4"),
                  .init("model.safetensors", 278064920, "ddffab9cbc7bf6dde941c6724841eeca8981fcfa81ca20ff8efff1396326d153"),
                  .init("model.safetensors.index.json", 44209, "54001cb4c11197119c206dde28e7be08e5872aab6c6d271aed339ec77e84f870"),
                  .init("tokenizer_config.json", 7308, "f7c61e32b7a17d19bf8e7037dcb74079a833e53ea9801f24008cac68458f03b7")
              ], estimatedAt4K: 1, estimatedAt8K: 2),
        .init(id: "qwen25-15b-mlx", name: "Qwen2.5 1.5B", categories: [.text], variant: "4-bit",
              purpose: "General chat and writing",
              repository: "mlx-community/Qwen2.5-1.5B-Instruct-4bit", revision: "8b403126fc14f14cfc99bb4cfa72ecbc129ea677",
              files: qwen25TokenizerFiles + [
                  .init("config.json", 784, "636d3e2a15e8914b8cf82b05cc2288a811f9bd93c3bf1afc00cab701a70b47c0"),
                  .init("model.safetensors", 868628559, "0979f33d1bc58afcf696d13f57977644e7b11a6f0eec3e631d8e9463d18c0717"),
                  .init("model.safetensors.index.json", 51569, "6b98634d5044f0e2ad45228a374f8445904e571f1082392d08a6ce54f5d517ca"),
                  .init("tokenizer_config.json", 7308, "f7c61e32b7a17d19bf8e7037dcb74079a833e53ea9801f24008cac68458f03b7")
              ], estimatedAt4K: 2, estimatedAt8K: 3),
        .init(id: "qwen25-coder-15b-mlx", name: "Qwen2.5 Coder 1.5B", categories: [.text, .coding], variant: "4-bit",
              purpose: "Write and explain code",
              repository: "mlx-community/Qwen2.5-Coder-1.5B-Instruct-4bit", revision: "b3252a2f97102b1fb1571fec2c9b27219a8536be",
              files: qwen25TokenizerFiles + [
                  .init("config.json", 785, "0708e236aa7b7db3c01bf8a46200e1a92d57f20fa668a7c430154bd6a21cdba5"),
                  .init("model.safetensors", 868628559, "daeab4764fb420d161721791cf2e509e2de81a7af4223646e7bed2bf82c57b58"),
                  .init("model.safetensors.index.json", 51569, "6b98634d5044f0e2ad45228a374f8445904e571f1082392d08a6ce54f5d517ca"),
                  .init("tokenizer_config.json", 7228, "dced901d401aa828f313a2baec70d0ce164653285812237b5285c7efd5b9e760")
              ], estimatedAt4K: 2, estimatedAt8K: 3),
        .init(id: "qwen25-vl-3b-mlx", name: "Qwen2.5 VL 3B", categories: [.vision], variant: "4-bit",
              purpose: "Describe images and answer questions about screenshots",
              repository: "mlx-community/Qwen2.5-VL-3B-Instruct-4bit", revision: "46d4cf06a06ffc1a766c214174f9cbed2f45bcab",
              files: [
                  .init("added_tokens.json", 605, "58b54bbe36fc752f79a24a271ef66a0a0830054b4dfad94bde757d851968060b"),
                  .init("chat_template.json", 1050, "ad60d90252ed0b0705ba14e2d0ad0fec0beac1ea955642b54059b36052d8bc96"),
                  .init("config.json", 1659, "7ed631bd2786d251cb38bd2a6a8a78c31bc1316f728bffa84b2d8954d3cfcd63"),
                  .init("merges.txt", 1671853, "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
                  .init("model.safetensors", 3073720461, "636982419c940321ac0f7793dc9dc3575a4ee4843a6b167b2e8c3d3cd25dacf4"),
                  .init("model.safetensors.index.json", 108307, "3dacd0399838beaa368c4a4278477096c861defca3cfdcdd6f947b62d349af32"),
                  .init("preprocessor_config.json", 350, "f2058c716eef96ccaed1cc1e2d0c08306b62586d535b28d9d08e691b2fab7ca0"),
                  .init("special_tokens_map.json", 613, "76862e765266b85aa9459767e33cbaf13970f327a0e88d1c65846c2ddd3a1ecd"),
                  .init("tokenizer.json", 11421896, "9c5ae00e602b8860cbd784ba82a8aa14e8feecec692e7076590d014d7b7fdafa"),
                  .init("tokenizer_config.json", 7256, "2f58f4bbd7bbce15d683f525954ef3a92cd82f5e06415a9c513859bf8ab72436"),
                  .init("vocab.json", 2776833, "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910")
              ], estimatedAt4K: 5, estimatedAt8K: 6),
        llamaVision,
        .init(id: "whisper-tiny-mlx", name: "Whisper tiny", categories: [.audio], variant: "Multilingual",
              purpose: "Transcribe a local audio file",
              repository: "openai/whisper-tiny", revision: "169d4a4341b33bc18d8881c4b69c2e104e1cc0af",
              files: [
                  .init("added_tokens.json", 34604, "9715fd2243b6f06a5858b5e32950d2853f73dd5bc201aafcf76f5082a2d8acd1"),
                  .init("config.json", 1983, "ffdccec4f3211f4c63310f2b7098f309fe70f3952cedc5e4d11e43f5b2379b98"),
                  .init("generation_config.json", 3747, "a5d5325911f16e74001a72fa13d6e208eee51548f994646de1f4b4cc8b35b512"),
                  .init("merges.txt", 493869, "2df2990a395e35e8dfbc7511e08c12d56018d8d04691e0133e5d63b21e154dc6"),
                  .init("model.safetensors", 151061672, "7ebd0e69e78190ffe1438491fa05cc1f5c1aa3a4c4db3bc1723adbb551ea2395"),
                  .init("normalizer.json", 52666, "bf1c507dc8724ca9cf9903640dacfb69dae2f00edee4f21ceba106a7392f26dd"),
                  .init("preprocessor_config.json", 184990, "9b5cd03a36fbb8a627c64d98a5b5b126ead95a77720723944487311f0110b666"),
                  .init("special_tokens_map.json", 2194, "e67ae3a0aaa99abcd9f187138e12db1f65c16a14761c50ef10eef2c174a7a691"),
                  .init("tokenizer.json", 2480466, "27fc476bfe7f17299480be2273fc0608e4d5a99aba2ab5dec5374b4482d1a566"),
                  .init("tokenizer_config.json", 282683, "2a4c4281cf9f51ac6ccc406fdc711a087afe6530f671fa7b80953edc498275ce"),
                  .init("vocab.json", 835550, "8f680bba319e01a653d2e8a5dbc17a9157179e0576e6ce74ce0c06356c6e24f9")
              ], estimatedAt4K: 1, estimatedAt8K: 1),
        .init(id: "embeddinggemma-2-bf16-mlx", name: "EmbeddingGemma 2", categories: [.embedding], variant: "BF16",
              purpose: "Create embeddings for semantic search and similarity matching",
              repository: "mlx-community/embeddinggemma-2-bf16", revision: "1a4ffddb7905d3f63486748deabe091a01fb6201",
              files: [
                  .init("1_Pooling/config.json", 90, "8759bdf7c77efc7df7723f64856a593c8943b71ee38baf2a88771fbaf78438f9"),
                  .init("2_Normalize/config.json", 97, "cdb09dfca347a56aa2d691744e38d5ad3c7cbc2834e7181272b9a15328b82524"),
                  .init("README.md", 4445, "947037e23c1010ce6d7a1a0ce138b605874671d0412e58c66c656b740e547796"),
                  .init("chat_template.jinja", 1016, "4b852efc0b9960283e735363331e6f325b33bc74bdbaa076f595bc4e9b94d85e"),
                  .init("config.json", 5258, "24bc60679eecb0a61bcf9f5ecf7b01bbd9603b8e47aa469fe9f0569e17c55ed9"),
                  .init("config_sentence_transformers.json", 1565, "031e56a498d33c349ab489a21885bcfe25b4fcba841149dc99e1e90d4a7c28f5"),
                  .init("model.safetensors", 1488914930, "ffaf2604b011ad0634022529bac930a4f6a2feba22687d8d5890434d186b459c"),
                  .init("model.safetensors.index.json", 117495, "2f178c9f396d7b5b8ddfbeedf2cd122f9ae4941e97a4f33f4cf0cd0936ef382a"),
                  .init("modules.json", 413, "3d02572a0455b832de67fb8e63a54981bc7e8b46e337c95e917bd8122a533bfd"),
                  .init("preprocessor_config.json", 511, "ea2ae257e901064abdd98dceb19f2b0da06af600bed15e0f99f5c85c37ee9d78"),
                  .init("processor_config.json", 1788, "168f6a08522f3ce5dea596d94d003af2fd691742d4f41fe1f9d8cce76bfbf69c"),
                  .init("sentence_bert_config.json", 747, "b1bcd9f2dce3ae863b359e87d0710b5dbc3314a59ecb4e2f97c7778fc8e4b228"),
                  .init("tokenizer.json", 32170510, "4d777ef5bdc1aa36227abdfb77c3e49e7b9c892d16e1b6bda41c393504828be4"),
                  .init("tokenizer_config.json", 1599, "17bd5d6e9364ca49a534e1502076593317c298d4a663623091ed45388f004874")
              ], estimatedAt4K: nil, estimatedAt8K: nil),
        .init(id: "clef-flash-4bit-mlx", name: "Clef Flash", categories: [.decision], variant: "4-bit",
              purpose: "Score a set of choices against text or images",
              repository: "mlx-community/clef-flash-4bit", revision: "b5adbe2c3a95200d4bf04a0727c8ec457157d5e1",
              files: [
                  .init("LICENSE", 11544, "bbedc3fda3305820b977265f01b8619d87570a6739de3a5582c3464840f1e57a"),
                  .init("README.md", 8408, "98c3712a002afd107eaad221499d9c086bd106445757fbfcd96d17bbf03daa1e"),
                  .init("chat_template.jinja", 7756, "a4aee8afcf2e0711942cf848899be66016f8d14a889ff9ede07bca099c28f715"),
                  .init("clef_mlx.py", 33670, "852223c944819a32fad5cf798d9d1dff30419820eaf5ad1f10cb9698afec97d5"),
                  .init("config.json", 3722, "c323f36eb35fb9349b2bde60b3e16ee3d86316e20a5166c91f4a0585286f0ec1"),
                  .init("generation_config.json", 116, "45707f8467bf4e54e112c6095a1b2d1f2d63651cf86816344cfff21f02dda0d4"),
                  .init("joint_head.safetensors", 243538016, "19cdcec8c81dc9212be320fff47462ab342fbc1278be4368fb3da71241cf5ba0"),
                  .init("joint_head_config.json", 119, "77efe959a38b5b17b241543e129e695f3c77465ece55a25985279bd8176279a0"),
                  .init("model-00001-of-00002.safetensors", 5349769710, "39894f085d844004c8e5c2394e45b5ab66bce4637ecdf23d92bf7c85cb66238f"),
                  .init("model-00002-of-00002.safetensors", 600449850, "40258d3d4f7225a0acbb45f4d34693465b98c8e2c0a4b0a512e536750379fcf3"),
                  .init("model.safetensors.index.json", 123592, "4518e4d98baed265cb25c5adb45839d5b69e0b9700f4bd573533392097bbb874"),
                  .init("processor_config.json", 1191, "d89ef49ce9cd37fbf510158e13c1ef063d9286411c1ec9049932dbe0487143b1"),
                  .init("tokenizer.json", 19989339, "a5cd9732badce41de57e6efce8302930ded1c1188c5f81feb2bd6c24c4a1941f"),
                  .init("tokenizer_config.json", 1190, "7d884d6eaf8142a3343a933ca5ab6ccc2fa93d52591cdbbe2ea33559bb2b503a")
              ], estimatedAt4K: nil, estimatedAt8K: nil)
    ]
}
