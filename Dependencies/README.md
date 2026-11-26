# Hugging Face Swift packages

The app and speech helper share these upstream library sources.

| Package | Upstream tag | Upstream commit |
| --- | --- | --- |
| [Swift Transformers](https://github.com/huggingface/swift-transformers) | 1.4.0 | 402a8a1105f52038b0949d9596981fc9e32bed17 |
| [Swift Hugging Face](https://github.com/huggingface/swift-huggingface) | 1.0.1 | 84ced3d4fa31b1bc8c74f420d346f690cb6b0f35 |

The sources and license files are copied from those commits. The manifests pin [Apple Swift Crypto 5.2.0](https://github.com/apple/swift-crypto/releases/tag/5.2.0) because the upstream manifests cap Swift Crypto below 5.0. The local copies exclude the upstream test targets and their test-only Replay dependency. The Xcode projects use relative paths to these copies, so a normal checkout carries the overrides.

Remove the overrides when both upstream packages support a patched Swift Crypto release. Update both projects and regenerate the dependency notices when changing the pins.
