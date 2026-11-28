# Data flows, model limits and acceptable use

Lit Loop is an independent macOS application. Apple, OpenAI, Ollama, Hugging Face and the model authors supply separate products and services. Product names identify compatibility. Generated answers and proposed tool calls can be wrong. Inspect commands and file changes, retain the client’s approval controls, and verify important results before relying on them.

## Where a request goes

| Action | Destination and data |
| --- | --- |
| Select Apple Intelligence or a supported MLX chat model | Lit Loop processes the model request on the Mac. Apple manages system model and speech assets. Codex tools, connectors and subprocesses can send their own requests. |
| Select an OpenAI model in the shared picker | The loopback router handles the request, then forwards its body and applicable client authentication headers to the OpenAI endpoint for the signed-in account. The client’s normal provider terms, usage limits and charges apply. |
| Select an Ollama or llama.cpp model | Lit Loop sends the request to the selected companion’s local endpoint. The companion controls its own storage, inference and downstream connections. Local routes omit the client’s OpenAI authorization header. |
| Browse or download a model | Lit Loop can reuse a verified local snapshot of a built-in catalog entry offline. Other links request revision and checksum metadata from Hugging Face. On a cache miss, its download infrastructure receives file requests. The optional shared-cache destination uses the installed Hugging Face CLI with the app’s environment and implicit token transmission disabled. Compatible local clients can read the same cached files. Online requests include ordinary connection metadata. Imported folders and separately run loaders require independent trust. |
| Check for software updates | GitHub and its delivery infrastructure receive feed and archive requests. The updater requests the signed feed and release archive anonymously. Disable automatic checks in Settings to control when these requests occur. |
| Enable network serving | The standalone server uses a bearer token. LAN traffic uses HTTP, so prompts, results and the token can be observed on the network. Use the default loopback setting for same-Mac clients, or restrict access to trusted tailnet peers. In LAN mode the listener binds to all IPv4 interfaces, so the addresses advertised in Settings do not restrict which interface can accept connections. Keep the copied access token and pasteboard contents private. |

Codex and companion apps control their own histories, logs, account data and retention. Lit Loop keeps preferences, model files and a recovery record locally. Audio transcription can stage a temporary local file. When reporting an issue, redact prompts, transcripts, tool results, local paths, route URLs and credentials. For removal, disconnect Codex first, then use the app’s storage controls to distinguish downloaded models from imported folders. [Codex recovery](codex-recovery.md)

## Apple Intelligence and token limits

Apple’s terms apply when you use Apple Intelligence through Lit Loop, including from Codex. For guidance on permitted use, usage limits and availability, consult Apple’s current [Apple Intelligence Usage Terms](https://support.apple.com/en-us/148587).

Apple documents a **4,096-token session context** for its default on-device model. In Lit Loop, **Models → Installed → Apple Intelligence → ⓘ** shows the capacity reported by the installed framework. Instructions, previous turns, tool definitions, tool results, the current prompt and the generated reply all use that window. For example, 3,500 tokens already in a 4,096-token window leave at most 596 for everything else. This is a per-session capacity. Lit Loop offers no daily token allowance or guarantee of a particular response length, throughput or availability. Hardware, OS, language, enabled features and model readiness matter. [Apple’s context-window guide](https://developer.apple.com/documentation/foundationmodels/managing-the-context-window)

For a fresh Apple Intelligence chat that exceeds the context limit, Lit Loop can retry without Codex’s desktop feature guide and optional tools. The retry keeps your prompt and other instructions, including Codex’s permission instructions. Requests with required tools or earlier assistant or tool output still use the full context.

If Codex reports `context_length_exceeded`, start a fresh chat, shorten the instructions or history, disable unused tools, or ask for a shorter reply. A large default tool profile can exhaust the window before the user’s question. Lit Loop uses the framework’s token count where available and surfaces model errors. Downloaded MLX chat models use their own limit, capped by the current Lit Loop runtime at 8,192 tokens. Other backends have their own limits.

Use the Apple model in accordance with Apple’s Foundation Models acceptable-use requirements. Keep human review for decisions affecting people’s rights and for actions taken by coding tools. Apple’s developer agreement also restricts using Apple-model outputs to train or improve other AI models. A model refusal should be shown to the caller. A token-limit notice, access token or model disclaimer does not supply permission for a restricted use. [Apple’s acceptable-use requirements](https://developer.apple.com/support/terms/acceptable-use-requirements-for-the-foundation-models-framework/) · [Apple Developer Program License Agreement](https://developer.apple.com/support/terms/apple-developer-program-license-agreement/)

## Downloaded models

The release archive contains runtime code. Weights are obtained separately. Check the pinned model card, its upstream license, and terms for your intended use before downloading, fine-tuning, serving or redistributing weights. A conversion to MLX or an ungated download does not change the upstream grant.

| Catalog entry | License evidence checked on November 27, 2026 |
| --- | --- |
| Qwen2.5 0.5B, 1.5B and Coder 1.5B Instruct | The pinned MLX cards and the upstream Instruct licenses identify Apache-2.0. [0.5B license](https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct/blob/main/LICENSE) · [1.5B license](https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct/blob/main/LICENSE) · [Coder 1.5B license](https://huggingface.co/Qwen/Qwen2.5-Coder-1.5B-Instruct/blob/main/LICENSE) |
| Qwen2.5 VL 3B Instruct | The pinned conversion points to the **Qwen Research License Agreement**. It limits the grant to research or evaluation and requires a separate license for commercial use. The public catalog decision remains open. [Upstream license](https://huggingface.co/Qwen/Qwen2.5-VL-3B-Instruct/blob/main/LICENSE) |
| Whisper tiny | The pinned Hugging Face card reports Apache-2.0. OpenAI’s original Whisper repository identifies MIT for its code and original weights. The bundled speech runtime has separate software notices. [Pinned card](https://huggingface.co/openai/whisper-tiny/blob/169d4a4341b33bc18d8881c4b69c2e104e1cc0af/README.md) · [Original Whisper license](https://github.com/openai/whisper#license) |
| EmbeddingGemma 2 BF16 | The pinned MLX card and Google’s upstream model card identify Apache-2.0. [Pinned card](https://huggingface.co/mlx-community/embeddinggemma-2-bf16/blob/1a4ffddb7905d3f63486748deabe091a01fb6201/README.md) · [Google model card](https://huggingface.co/google/embeddinggemma-2) |
| Clef Flash 4-bit | The pinned MLX card, Cloudflare’s Clef Flash and its Qwen3.5-9B base identify Apache-2.0. Clef’s download includes a Python loader. Inspect the loader before executing it in another runtime. [Pinned card](https://huggingface.co/mlx-community/clef-flash-4bit/blob/b5adbe2c3a95200d4bf04a0727c8ec457157d5e1/README.md) · [Cloudflare model card](https://huggingface.co/Cloudflare/clef-flash#license) · [Qwen base](https://huggingface.co/Qwen/Qwen3.5-9B) |

The catalog pins the repositories and revisions below each entry’s definition. Follow the revision-specific model card in Model Details. Models imported from a folder or a pasted link can have different licenses. [Catalog and pinned revisions](../Lit%20Loop/ModelCatalog.swift) · [Bundled dependency notices](../Lit%20Loop/ThirdPartyNotices.txt)
