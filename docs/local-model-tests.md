# Local model tests and feedback

On November 26, 2026, we tested Lit Loop 1.2.0 build 35 on an M1 Max MacBook Pro with 32 GB of unified memory and macOS 27.2.1. Each trial used a fresh, read-only Codex CLI sub-agent with a readable task. A pass required a shell call and an exact reply containing a marker found only in the test file.

| Model | Runtime and quantization | Exact file reads |
| --- | --- | ---: |
| Qwen3-4B-Instruct-2507 | Lit Loop, MLX 4-bit | 3/3 |
| Qwen2.5 Coder 1.5B Instruct | Lit Loop, MLX 4-bit | 0/3 |
| Qwen2.5 Coder 1.5B Instruct | Ollama, GGUF Q4_K_M | 0/3 |
| Qwen2.5 1.5B Instruct | Lit Loop, MLX 4-bit | 0/3 |

The smaller models handled short text prompts and sometimes replied with JSON resembling a tool call. In this test, the more capable 4B model consistently used the shell. It still misread line ranges and gave incorrect citations in a longer documentation review. Tool reliability depends on the model, the tools available, and the amount of context. ChatGPT desktop delegation has a separate limit. In our tests, local sub-agents sometimes received an opaque task they could not read.

## Try it on your Mac

1. Create a scratch project folder with a `marker.txt` file containing one unique line. Keep that line out of the prompt.
2. Start a fresh Codex chat in that project, select the local model, and ask it to read `marker.txt` with the shell and return the exact line. Check the tool activity for a real file read.
3. Repeat in three fresh chats and count the exact matches that followed a successful shell read.

We’d especially like results from **M3 or newer Macs**, including machines with more unified memory. Our measurements cover one M1 Max Mac. Share your Mac model, chip and unified memory, macOS and app versions, exact model and quantization, runtime, Codex CLI or desktop, direct chat or sub-agent, tools enabled, and your pass count. If you time the test, note whether the model was already loaded. A short synthetic error or tool trace is enough. Redact credentials, private paths, and project content before posting. [Submit your results in GitHub Issues](https://github.com/thierryc/lit-loop-release/issues/new?title=Local%20model%20test%20results)

## Local vision inference

On November 30, 2026, Lit Loop downloaded both pinned 4-bit checkpoints through its library on an Apple M1 Max with 32 GB of unified memory and macOS 27.2.1. The test used an authenticated loopback Responses endpoint and an isolated Codex configuration.

| Model | Runtime | Result |
| --- | --- | --- |
| Llama 3.2 Vision 11B Instruct | Managed MLX-VLM 0.8.1 | Returned `bicycle` for a bicycle doodle and called a blank control unclear under the same prompt. The worker exited after the configured five-minute idle period. The same endpoint reloaded the model and returned `bicycle` again. |
| Qwen2.5 VL 3B Instruct | Native Swift MLX | Read `27` and `64` from two separate images. |

The installed Codex client listed both models in its picker. The endpoint rejected a request without the bearer token before loading Llama. The opt-in `testLiveLlamaVisionDownloadAndIdleReload` Xcode test reproduces the run. [Test setup](../README.md#build-and-verify)
