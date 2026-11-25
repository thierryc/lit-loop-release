# Revised plan for Lit Loop and companion apps

## Product direction

Focus Lit Loop on the built-in Apple Intelligence model, downloadable MLX models, and the shared Codex picker. macOS supplies the Apple Intelligence model through Foundation Models. The download and import flows in Lit Loop should offer compatible MLX folders, with category filters for capabilities the app can actually serve. Either Apple option should work on its supported Macs with both companion apps absent.

| Owner | Responsibilities |
| --- | --- |
| Lit Loop | Start and stop the selected Apple Intelligence or MLX model, manage its own MLX downloads, serve Codex requests, and restore picker settings on disconnect. |
| Llama App for macOS (optional) | Install and update llama.cpp, discover and download GGUF models, manage their settings and storage, and load or unload them for inference. |
| Ollama (optional) | Install and serve Ollama models and own its standalone ChatGPT integration. |

Users can install Llama App for macOS when they want to run GGUF models. A future Codex picker integration can discover those models at `http://localhost:9931/v1/models` and send requests to Llama App’s running server. [Llama App README](https://github.com/ggml-org/Llama-macOS#how-it-works)

## Delivery sequence

1. **Make the Apple path self-contained.** Remove the llama.cpp installer, executable selector, GGUF recommendations, and runtime checks from first-run setup for new users. Keep Start, Stop, Use in Codex, Test Model, and Manage Storage. Use one active Apple model at a time initially. Make the menu switch name the selected model, such as Apple Intelligence or the selected MLX model. Keep the full tool check user-initiated.
2. **Hand off GGUF management.** Put **Open Llama App** in Settings, with **Get Llama App** linking to its official download when absent. A user who only wants Apple models can skip this entirely. Existing GGUF users should still see their files, locations, and an explicit transition action. Let an active legacy session finish or disconnect normally. Recover any outstanding Codex settings before retiring its runtime. Offer Reveal in Finder for imported files and all shards of split downloads. Verify that Llama App can discover or use a representative existing model before retiring the legacy launch path. Leave moves, downloads, and deletion to the user.
3. **Evaluate GGUF in the shared picker separately.** The first release can open Llama App for GGUF use. For a later optional picker connection, test discovery, model IDs, streaming Responses, cancellation, and a tool round trip with the actual Llama App release and a suitable model. Upstream llama.cpp documents Responses, but listing a model alone cannot establish Codex compatibility. If verified, let users select which external models to include. Forward only their requests to the configured loopback endpoint with its own credentials. If Llama App quits, mark its models unavailable and keep GPT and the Apple route working. [llama.cpp server API](https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md#post-v1responses-openai-compatible-responses-api)
4. **Verify the upgrade.** Test a fresh Apple-only install, an MLX-only setup, an existing GGUF library, an active legacy connection, and installations with each companion present or absent. In a temporary Codex profile, verify GPT stays first, run a fresh Apple chat, then disconnect and compare the restored settings. Test external model names that collide, a stopped companion, and a Codex catalog update. Retire GGUF-specific setup and packaging once the migration checks pass.

## Menu behavior

Keep the selected Apple Intelligence or MLX model available independently of either companion. Show an **Ollama** switch beneath them only when Lit Loop detects an existing Ollama configuration for Codex. Keep **Open Lit Loop**, **Settings**, and **Quit Lit Loop** in their current order.

When Ollama owns the configuration, the switch is read-only and mirrors Ollama’s ChatGPT setting. While Lit Loop manages a shared picker, the switch adds or removes the configured Ollama models from that picker. The saved preference applies only in this mode. User-initiated picker changes prompt to restart a running ChatGPT, with the Lit Loop icon and **Any running task will stop.** Cancel preserves the current settings.

## Shared picker behavior to preserve

1. **Separate detection from preference.** In `CodexIntegration`, identify Ollama’s configured loopback Codex endpoint and its associated readable model catalog. When Lit Loop’s router is active, inspect the recorded upstream configuration so the row stays visible. Merely installing Ollama or finding an old catalog is insufficient. Refresh on launch, when the menu opens, and after relevant configuration changes. A stopped server is an availability issue; it does not erase the configuration or preference.

2. **Add the independent switch.** In `LoopState` and `MenuPanel`, track detected configuration, saved preference, and work in progress separately. Initially follow Ollama’s connection when there is no saved managed-picker preference. On an explicit off-to-on action, validate the configuration and apply it to any active picker. After success, save the preference and show **“Ollama configuration is enabled.”** Show the confirmation in the menu with an accessible status announcement. On failure, keep the previous preference and show the reason. Relaunching restores the preference silently. Keep a disabled, off switch for a previously configured Ollama connection. Hide the row when there is no Ollama configuration.

3. **Make Ollama optional in routing.** Use the existing standalone path that takes the signed-in native Codex catalog as its source, routes the selected local model to Apple Foundation Models or MLX, and preserves the authenticated OpenAI route for GPT. With Ollama opted in, use its detected catalog and route. Preserve model IDs, capabilities, visibility, and the user’s default. Verify standalone GPT routing and streaming before enabling this path for users.

4. **Apply reversible configuration changes.** Build the derived catalog in Lit Loop’s Application Support directory. Before changing Codex’s catalog path or endpoint, record each affected key’s previous presence, value, and the value Lit Loop intends to apply. Use the existing version-checked Codex configuration API for one batch of key-level edits. Support request compression in the router so the app can inherit Codex’s preference. Leave model selection, authentication, and unrelated settings under their existing owners. On disable or crash recovery, restore only keys that still match Lit Loop’s values. Remove an app-introduced key only when it was originally absent. Preserve subsequent user edits and verify recovery before clearing the record.

5. **Handle updates and existing installations.** Refresh from the upstream catalog when it changes and after a Codex update. Preserve new metadata and model retirements when regenerating the derived catalog. Replace generated files atomically and reload or prompt for a restart when needed. Validate the effective model list and routes against the installed client. If the new client is incompatible, recover the upstream configuration and report the local integration as unavailable. Recognize existing restore records before migrating their format. Preserve an already active shared picker on upgrade, and initialize its Ollama preference from its recorded upstream.

## Picker order

1. Start with the current signed-in Codex catalog. Keep the effective GPT default first among visible models and retain the relative order of the other OpenAI models. Identify OpenAI entries by their IDs in that catalog. An Ollama model such as `gpt-oss:20b` belongs with Ollama even though its name begins with `gpt-`.
2. Append the enabled Lit Loop model (Apple Intelligence or MLX), then any enabled Ollama entries in their existing order. If Llama App picker support ships later, append its selected GGUF models after these entries. Include each upstream OpenAI ID once. Reject a conflicting local ID before applying the catalog.
3. Write consecutive `priority` values in that order to the generated `shared-picker-models.json` only. Lower numbers appear first. Rebuild from the current source catalogs on every refresh so a newly offered OpenAI model appears ahead of the local entries. Leave the user's saved `model` setting alone.

## Naming and ownership

| Name | Owner and purpose |
| --- | --- |
| `integrations.ollama.enabled` | Lit Loop UserDefaults key. Stores user intent across launches. |
| `shared-picker-models.json` | Lit Loop’s generated combined catalog. Keep the existing filename. |
| `codex-restore.json` | Lit Loop’s recovery record. Add a schema version and support the existing unversioned format. |
| `codex-models.json` | Existing runtime catalog for the single local model. Keep its endpoint stable. |
| `config.toml`, `models_cache*.json`, `ollama-launch-*.json` | Codex or Ollama owns these files. Read upstream catalogs as inputs. Use the Codex API for scoped settings edits. |

Use lowercase kebab-case for app-owned JSON filenames and dotted lowercase names for persistent preferences. Keep detection and server health in memory. Put app-owned persistent files under `~/Library/Application Support/Lit Local Loop/`.

## Acceptance tests

- No Ollama configuration, installed-only Ollama, and stale catalog each yield no Ollama row. Apple Intelligence and supported MLX models still work.
- Valid configuration reveals the row. Enabling shows the exact confirmation once. Relaunch, disable, disappearance, return, and failed enable all preserve the expected state.
- Verify both fresh setups and upgrades with an already active router. Switches cannot race during a configuration write.
- Test standalone GPT and a local chat, then GPT, Ollama, and a local chat with Ollama enabled. Check streaming, tool calls, model ordering, the configured GPT default, and credential isolation.
- Check the actual Codex model list after restart with multiple GPT entries and an Ollama model named `gpt-oss:20b`. Every visible OpenAI entry must precede the local entries. Repeat after an upstream model is added and after the Lit Loop model is removed.
- Simulate a Codex catalog update, concurrent user edit, and interruption during enable or disable. Verify newly added models appear, retired entries disappear, unrelated settings survive, and originally absent keys return to inheritance.
- Run automated tests in temporary Codex homes, then smoke-test the built app through the macOS menu and a fresh Codex chat before release.
