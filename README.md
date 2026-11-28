# Lit Loop

Lit Loop installs and serves Apple MLX models on your Mac. Use **Models** to choose and run a model, **Apps** to connect a client, and **Settings** to manage storage and the server. Closing the window leaves the app in the menu bar. Quit to stop the server.

## Install from a disk image

Open the Lit Loop DMG in Finder. Drag **Lit Loop** to the **Applications** folder on the right, eject the disk image, then open Lit Loop from Applications.

## Models

[Browse the Apple MLX model catalog on the Lit Loop website](https://thierryc.github.io/lit-loop-site/apple-mlx-models.html).

Under **Models → Discover**, filter by **Text**, **Coding**, **Vision**, **Audio**, **EmbedModel**, or **Decision Model**. Each entry links to its Hugging Face model card. Select **Download** to install an entry that fits your Mac. Lit Loop verifies the files against a pinned model revision before adding the model to **Installed**. Use **Import Folder…** for an existing supported model. The **Codex picker** tag identifies chat models that Lit Loop can expose to Codex once connected. To serve a chat model directly, open its three-dot menu in **Models → Installed** and choose **Start Server**. Its first inference request loads the model.

| Model | Capability |
| --- | --- |
| Apple Intelligence | On-device text and, on supported macOS 27 systems, image understanding. Spoken recordings use Apple’s on-device speech recognizer. macOS may download language assets on first use. It requires a supported Mac, macOS 26 or later, and Apple Intelligence enabled in System Settings. |
| Qwen2.5 Instruct 0.5B, Instruct 1.5B and Coder 1.5B Instruct (4-bit) · **Recommended** | The Instruct models handle short text prompts. Look under Coding for the Coder variant. |
| Qwen2.5 VL 3B 4-bit | Text and image input through the Responses endpoint. Vision imports must match the supported model configuration and image processor. |
| Whisper tiny | Offline speech transcription with MLX. Start the model, choose **Transcribe File…**, and select a local recording. Transcription uses the Mac’s language by default. |
| EmbeddingGemma 2 BF16 | Download the embedding model and its preprocessing files. Use **Show in Finder** to open the folder for use with the embedding runtime on its model card. |
| Clef Flash 4-bit | Download the decision model, joint head, and MLX loader. Use the loader described on its model card to score choices. |

The app runs Apple Intelligence on-device rather than using Private Cloud Compute (PCC), so it won’t count toward your daily limit.

I’ll contact Apple to see whether PCC can be enabled for this use case. If anyone has a contact at Apple who can help, please let me know.

For Whisper, EmbeddingGemma 2 and Clef Flash, choose **Download & Start** in Discover or **Start** after installation. Whisper starts its local transcription server. The two Python models open in Terminal using Python 3.11 or later for Apple silicon. On first start, Terminal asks to install the pinned packages in a dedicated environment. It runs the example and leaves the loaded model available as `model` at the Python prompt. Enter `exit()` to unload it.

For a local Python example, open the three-dot menu beside an installed Clef Flash or EmbeddingGemma 2 model and choose **Build a Python example…**. The same action is available in model details. Copy the code, install the displayed packages in a separate Python environment for that model, and run it to score two choices or compare a query with a document. Opening the example and copying its text leave the weights unloaded.

The [Recommended Models guide](https://thierryc.github.io/lit-loop-site/recommended-models.html) lists the MLX chat models marked **Recommended** in Lit Loop, along with example Macs and memory budgets. See [Local model tests and feedback](docs/local-model-tests.md) for Codex file-read results and how to share your own.

Downloadable models require Apple silicon and macOS 27 or later. Lit Loop runs Whisper in a bundled helper so the speech and language runtimes can use their pinned MLX dependencies independently.

### Use local models in Claude Code

Open **Apps → Claude Code → Connect**, choose Apple Intelligence or an installed MLX chat model, then choose a project folder. Lit Loop opens Claude Code in Terminal with a session-specific key for a localhost Messages endpoint. The first prompt loads the selected model. **New Session** lets you choose another model. **Disconnect** closes the Claude endpoint for all of these sessions. Your Claude and Codex settings are preserved.

**Read files** starts with one tool for small-context models. **Standard Claude Code tools** enables the CLI’s built-in tools with its normal permission prompts. Tool definitions and history consume context. Replies are limited to 512 tokens in this launcher, and the gateway reports estimated usage. Anthropic classifies routing Claude Code to non-Claude models as unsupported. [Claude Code gateway documentation](https://code.claude.com/docs/en/llm-gateway)

### Choose a models folder

Open **Settings → Models → Choose Folder…**. The existing library defaults to `~/Library/Application Support/Lit Local Loop/Models`. Choosing another folder directs future downloads there and indexes supported existing models, including Hugging Face snapshots. Choose **Restore Default Folder** to send future downloads back to the original folder. Existing library entries keep their locations. Use **Refresh Library** (⌘R) to rescan the folder. If an external drive is unavailable, reconnect it and click **Retry**, or choose another folder.

**Download** in Discover and **Download from Link…** first look for the exact pinned revision in the Hugging Face Hub cache. Lit Loop checks the size and checksum of every file in the model manifest. A verified snapshot is added in place, including when the download drive is full or disconnected. By default, new downloads go into the configured Lit Loop models folder. Turn on **Settings → Models → Save new downloads to the Hugging Face cache** to let compatible Hub clients reuse new downloads, too. The setting applies to future requests. For links outside the built-in catalog, Lit Loop contacts Hugging Face for the revision and checksums.

The default Hub cache is `~/.cache/huggingface/hub`. Lit Loop honors the Hub cache environment variables available to the app and also checks a Hub cache in the selected models folder. **Remove from Library** removes a shared snapshot’s entry and leaves its files available to other apps and revisions. For a cache miss with the switch on, Lit Loop runs the official `hf download` for the exact commit and required filenames, then verifies the snapshot before adding it. If the CLI or cache drive is unavailable, choose **Use Lit Loop folder for this download** to change the destination for that request. Cache hits work without the CLI. Lit Loop fetches the model’s required files. An offline client can open the snapshot folder directly or request those filenames with `hf_hub_download` or `snapshot_download(..., allow_patterns=required_files, local_files_only=True)`. A client requesting the entire repository may also require files such as the model card. If another app prunes a snapshot, refresh the library and download the model again from Discover or its original link. [Hugging Face cache layout](https://huggingface.co/docs/huggingface_hub/guides/manage-cache)

Catalog downloads in a custom folder live in a dedicated `.lit-local-loop` subdirectory. **Move to Trash** asks for confirmation before removing an app-managed model. **Remove from Library** forgets an imported model and keeps its files on disk. **Manage Storage…** also shows interrupted downloads and legacy GGUF files. For a legacy GGUF model, use **Copy Llama Preset** and add it to Llama App’s `~/.config/llama/models.user.ini`. [Llama App model settings](https://github.com/ggml-org/Llama-macOS#custom-model-settings)

## Apps and Codex

### Start a local Codex chat

1. In Lit Loop, open **Apps** and choose **Connect** next to ChatGPT. Follow the restart prompt if it appears and keep Lit Loop running.
2. In the **ChatGPT desktop app for Mac**, select **Codex** and stay in that mode. Open an existing local project or add the folder you want Codex to work in. Start a **new chat** from that project so the chat can access its files. [ChatGPT desktop quickstart](https://learn.chatgpt.com/docs/quickstart) · [Local projects and chats](https://learn.chatgpt.com/docs/projects)
3. Before sending your first message, choose an available local model from the Codex model picker. Start with a short, focused task.

**When switching models, open a new chat in the same project.** Codex can carry earlier messages and tool results into the next turn. When a long chat is compacted, Codex can carry part of that history forward in an encrypted summary that Lit Loop’s local models can’t read. If you see the encrypted summary error, switch back to the model that compacted the chat to continue there. To continue with a local model, paste a short plain-text handoff into the new chat. Include the goal, key decisions, relevant files and the next step. [How compaction works](https://developers.openai.com/api/docs/guides/compaction)

**Experimental limits.** Many local models have much smaller context windows than large cloud models such as GPT or Claude. Project instructions, file excerpts, chat history, tool definitions and output, and the model’s reply all share that space. Even a fresh chat can run out of room with large inputs or many tools enabled. Keep tasks small, include only the files and tools you need, and expect tool support to vary by model. You can find this guide under **Help** in Lit Loop’s sidebar.

### Connect and manage models

In **Apps**, choose **Connect** next to **ChatGPT** to publish available Apple Intelligence and installed MLX text and vision models together in Codex. They appear below the OpenAI models, with GPT as the default. Connect starts a loopback service. Opening the picker reads model metadata. The first prompt initializes the requested model. MLX requests run in order and switching MLX models releases the previous weights. The menu-bar Codex switch controls the same connection. When ChatGPT is running, confirm **Restart ChatGPT** to apply the change. **Cancel** restores the switch.

The shared picker follows updates to the source model catalogs and the Codex client. Disconnecting restores the settings Lit Loop still owns and preserves intervening user edits. A fresh offline Codex profile without a cached native catalog can use the separate local provider.

With the shared picker connected, quitting Lit Loop leaves ChatGPT open and keeps local models in the picker. A background router keeps GPT available, and local requests ask you to reopen Lit Loop. Reopening Lit Loop makes the local models available again. If macOS asks, allow Lit Loop under **System Settings → General → Login Items & Extensions**. To remove the picker entries and stop the router, use **Apps → ChatGPT → Disconnect**. Quitting a separate-provider connection restores its previous settings.

Open **Llama App** from Apps to manage GGUF models, or **Ollama** to manage Ollama models. The Ollama switch in Apps reflects Ollama’s ChatGPT setting when configured. When Lit Loop manages the shared picker, use that switch to include or remove Ollama models.

In **Apps → Companion apps**, the Ollama and llama.cpp switches appear while their respective Mac apps are running. Connect the shared Codex picker to use them. The Ollama switch publishes the models chosen in Ollama’s ChatGPT settings. The llama.cpp switch publishes the text-generating models from Llama App’s local server, including unloaded models. Their picker names end in **· llama.cpp**. Llama App handles loading when a request arrives. Companion switches are managed in **Apps**. The menu bar switch controls the Codex connection.

Codex can send a delegated task in multiple text parts or put a literal task sentence after its routing header in a field named `encrypted_content`. Lit Loop prefers explicit text and recognizes a literal sentence in that field when it is the only payload. The task enters the model as user input. If only opaque data is available, the bridge returns an input error before streaming. The system model also enforces its context budget, including developer instructions and tools.

## Server and settings

**Start Server** makes the model available independently of Codex. The default model endpoint is `http://127.0.0.1:18080/v1`. While the server is running, use **Settings → Network → Copy Endpoint and Access Token** for the current URL, model ID, and bearer token.

| Endpoint | Use |
| --- | --- |
| `GET /v1/models` | List the serving model. |
| `POST /v1/responses` | Send text, an inline image to a vision-capable model, or spoken audio to Apple Intelligence. For audio, use a user content part with `type` set to `input_audio` and `audio_url` set to an inline base64 audio data URL. |
| `POST /v1/audio/transcriptions` | Send a recording to Apple Intelligence or Whisper in the multipart `file` field. To specify the spoken language, include a lowercase ISO code in the optional `language` field. The result contains the transcript in `text`. |

**Allow network access** defaults to **This Mac only**. **Tailscale** uses the active tailnet address and **This network** serves clients on the local network. Clients need the model server’s access token. The shared Codex picker stays on loopback. Stop the model to change the port or network mode.

**Unload when idle** releases MLX model memory after 5 minutes, 15 minutes, or 1 hour. The next request reloads the model. **Off** keeps it resident until another MLX model needs memory or its service stops. **Launch at login** starts the app in the menu bar. **⌘,** and the menu-bar **Settings…** item both open the main window’s Settings page.

## Software updates

Lit Loop uses signed GitHub Releases for automatic updates. See [update settings and release instructions](docs/updates.md).

## Build and verify

Open the Xcode project in Xcode 27 with the Metal toolchain installed. Resolve the pinned Swift packages and build the **Lit Loop** scheme. The deployment target is macOS 15. Regenerate the project from `project.yml` with XcodeGen after changing targets or packages.

Run **Product → Test**. Supply `LIT_LOOP_MLX_FIXTURE` with a local text-model directory, optionally `LIT_LOOP_SECOND_MLX_FIXTURE` with a different text model to test switching back and forth, `LIT_LOOP_CODEX_CLIENT` with the installed Codex executable, and `LIT_LOOP_CODEX_PROBE=1` for live model and CLI checks. The optional `LIT_LOOP_LIVE_GPT` and `LIT_LOOP_LIVE_OLLAMA` checks accept provider model IDs. Set `LIT_LOOP_TEST_CACHED_MODEL_HUB` to a Hub cache with the pinned Qwen2.5 0.5B snapshot to exercise cache reuse while the configured download folder is unavailable. To exercise a real shared-cache download, set `LIT_LOOP_TEST_SHARED_HUB_ROOT` to a temporary directory and `LIT_LOOP_TEST_HUB_PYTHON` to a Python interpreter with `huggingface_hub`. This test seeds one configuration file, downloads the pinned SmolLM2 weights through Lit Loop, and opens the same snapshot offline before and after library removal. Set `LIT_LOOP_TEST_MLX_PYTHON_LOAD=1` when the interpreter also has `mlx-lm` to run a forward pass. Prefix environment names with `TEST_RUNNER_` when passing them through xcodebuild.

With a model running, **Apps → Model Diagnostics…** can check a response or explicitly run **Check Codex Tools** in a temporary folder. Before releasing Codex subagent support, verify that a real Codex desktop subagent selected as `lit-loop-apple` completes a fresh task through the candidate build. This release check exercises the desktop subagent request format.

## Privacy, licenses and recovery

Apple Intelligence shares one session context across instructions, chat history, tool definitions and the reply. Open the model’s details to see the capacity on your Mac. Choosing an OpenAI model sends the request to OpenAI through the local router. Check the selected model and the client’s enabled tools before sharing sensitive material. [Data flows, model limits and acceptable use](docs/privacy-and-models.md)

Before connecting Codex, you can save a private copy of your user configuration. If a connection stops working, the recovery guide identifies each setting Lit Loop changes and explains how to restore earlier values while preserving later edits. [Codex configuration and manual recovery](docs/codex-recovery.md)

Lit Loop’s original code and documentation are released under the [MIT License](LICENSE). Each downloaded model, third-party library and brand mark has its own terms. Review generated output before using it or letting a coding client act on it. [Rights and distribution](docs/rights.md) · [Dependency notices](Lit%20Loop/ThirdPartyNotices.txt) · [Report a security issue](SECURITY.md) · [Public release review](docs/release-readiness.md)
