# How Lit Loop changes Codex and how to undo it

**Normal quit.** Finish any active Codex tasks, then choose **Quit Lit Loop**. If the apps are connected, Lit Loop warns that running tasks can stop and asks you to confirm **Disconnect and Quit**. Lit Loop restores the previous Codex settings before it closes, including when macOS logs out, restarts, or shuts down normally. If ChatGPT or a Codex CLI session was already open, restart it to load those settings. If restoration fails, Lit Loop stays open and offers **Connection Help**.

**Disconnect while Lit Loop stays open.** In Lit Loop, choose **Apps → ChatGPT → Disconnect** and follow the restart prompt. Finish active work before disconnecting or removing Lit Loop.

## Reconnect and resume work

Open Lit Loop and choose **Apps → ChatGPT → Connect**. Follow any restart prompt, then start a new Codex chat in the same project and choose a local model. If an interrupted chat still fails, resume it with its original model when available, or copy a short plain-text handoff into the new chat.

## If Codex points at a stopped Lit Loop

After a force quit or unexpected shutdown, reopen Lit Loop on the same Mac and with the same Codex home. On startup, Lit Loop uses its recovery receipt to restore the settings it still owns and stays disconnected. Then restart ChatGPT or the Codex CLI. If Lit Loop reports that recovery failed or the app is unavailable, follow **Manual recovery** below.

## What Connect writes

Lit Loop starts the installed Codex executable’s app-server, requests the user configuration layer with `config/read`, and sends `config/batchWrite` edits against the version and file path Codex reported. This is usually `~/.codex/config.toml`. A custom Codex home, managed settings or a selected profile can change the effective configuration. Inspect the **user** file for the client you connected. Project and policy files can take precedence.

| Mode | Entries in the user TOML | How the models appear |
| --- | --- | --- |
| Shared picker (receipt version 2) | Two top-level keys, `openai_base_url` and `model_catalog_json` | The URL points at a random loopback port and a private per-connection path. The file points at Lit Loop’s generated `shared-picker-models.json`. It combines the client’s cached OpenAI entries with available local chat models and enabled companion models. |
| Separate provider (version 1, including offline setup without a native catalog) | A `[model_providers.lit-local-loop]` table containing `name`, `base_url`, `wire_api`, `model_catalog_url`, `requires_openai_auth` and `experimental_bearer_token` | The provider’s catalog endpoint supplies model IDs. Selecting it for new chats can also set the top-level `model_provider` and `model`. |

The receipt is `~/Library/Application Support/Lit Local Loop/codex-restore.json`. The historical folder name is intentional. New receipts include a canonical `configPath` for the user file. Use that path for recovery. Earlier receipts, including build 27, lack it. Confirm the original Codex home before disconnecting. The receipt records individual values before and after the change. In shared mode, `upstream` also records effective settings for routing. **Restore from `original`.** Restoring from `upstream` could copy a managed or inherited setting into your personal configuration. The receipt and config can contain bearer tokens or private loopback URLs. Keep them out of support tickets, screenshots and Git.

## Manual recovery if Lit Loop cannot disconnect

1. Finish active work and close the affected clients. Try quitting Lit Loop normally. If it stays open because restoration failed, leave it open while you repair the settings. If it quits, the picker works after restarting, and the receipt is gone, recovery is complete.
2. Make private copies before editing. The example below uses the shell’s Codex home. Substitute the actual user file if the desktop app uses a different one. You can also run this before your first connection to save a pre-connection snapshot.

   ```sh
   cfg="${CODEX_HOME:-$HOME/.codex}/config.toml"
   support="$HOME/Library/Application Support/Lit Local Loop"
   backup=$(mktemp -d "$HOME/lit-loop-recovery.XXXXXXXX")
   (umask 077
    if [ -f "$cfg" ]; then cat "$cfg" > "$backup/config.toml"; fi
    if [ -f "$support/codex-restore.json" ]; then
      cat "$support/codex-restore.json" > "$backup/codex-restore.json"
    fi)
   ```

3. Open the TOML and the receipt in a local editor. For each key in `applied`, compare its **current value** with the recorded value. If they match, restore the corresponding `original` value. A missing or JSON `null` original means remove that key from the user layer. TOML has no null literal. Preserve subsequent user edits, comments, unrelated providers and profiles. If an entire provider table differs, preserve it and reconcile the changed fields individually.
4. In **shared mode**, examine both top-level keys. For example, if both originals are null and both current values still match Lit Loop’s values, remove just those two assignments. If Ollama previously supplied a catalog and endpoint, restore both original strings, including their paths. Place top-level settings before TOML table headers.
5. In **separate-provider mode**, remove the exact Lit Loop provider table if it still matches and was originally absent. If `model_provider` still selects `lit-local-loop`, restore its original value or remove that assignment if originally absent. Do the same for `model` only if it still selects the recorded alias. Check any profile you manually configured to use that provider.
6. Restart Codex. Verify that a new chat opens with your expected provider, the previous catalog is visible, and an ordinary request reaches the intended model. If Lit Loop is still open, try quitting it normally again. Only after verification, move a leftover receipt into your private backup with Lit Loop closed. On the next Connect, Lit Loop can generate a fresh catalog and receipt.

**Missing or unreadable receipt.** If you have a trusted backup of the receipt for this connection and Codex home, restore it and try quitting Lit Loop normally again. Otherwise, use the pre-connection snapshot or a trusted system backup to compare the affected keys with the Codex client closed. If you know you previously used stock defaults, remove only the two shared-mode overrides or the dedicated provider settings that you can identify as Lit Loop’s. If your previous endpoint or profile is uncertain, preserve the file and recover the original values from its owner. Replacing the whole TOML with an older copy can discard intervening edits. Once you verify that Codex works with its previous settings, you can force quit Lit Loop if the missing receipt still blocks a normal quit. The generated catalog can be regenerated. Codex login data, chat history and model downloads are unnecessary for this repair.

**Editing your own provider or catalog.** Disconnect first. Make the change in your user TOML, then restart and verify Codex before reconnecting. Edits to Lit Loop’s generated catalog can be overwritten on refresh. The standalone server’s endpoint, access token and model ID are available in Settings → Network while it runs. Treat that access token as a secret. Connecting again creates a new shared picker address. [Codex integration implementation](../Lit%20Loop/CodexIntegration.swift)

### Example of a manually owned standalone connection

With the shared picker disconnected, start the desired model’s standalone server. For the default **This Mac only** port, the following is an example user-config table. Choose a new provider name if you already have one with this name. Substitute the port and host shown by your running server.

```toml
[model_providers.lit-loop-manual]
name = "Lit Loop standalone"
base_url = "http://127.0.0.1:18080/v1"
model_catalog_url = "http://127.0.0.1:18080/codex-models.json"
wire_api = "responses"
requires_openai_auth = false
env_key = "LIT_LOOP_MODEL_TOKEN"
```

In an interactive **zsh** terminal, enter the current **standalone model access token** at the hidden prompt. Substitute the model ID shown in Lit Loop for `MODEL_ID`. This selects the provider for this invocation. The environment variable is available to that terminal and the processes it launches.

```zsh
read -rs 'LIT_LOOP_MODEL_TOKEN?Lit Loop model access token: '
echo
export LIT_LOOP_MODEL_TOKEN
codex -c 'model_provider="lit-loop-manual"' -m MODEL_ID
unset LIT_LOOP_MODEL_TOKEN
```

When finished, remove only the table you added. This example does not require changing the shared catalog, the default model or any ChatGPT login setting.
