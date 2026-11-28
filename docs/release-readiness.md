# Public release review

**The first release is Lit Loop 1.2.0 (build 44).** The Installed Models empty state centers beneath the model list. VirtualBuddy verified the shutdown and reconnection flow in build 39, onboarding in build 40, and the split model sidebar in build 41. The exact build 43 DMG passed Gatekeeper and first launch in a fresh VirtualBuddy account.

The [local model test guide](local-model-tests.md) describes the supported test workflows and model limits.

| Area | Finding | Evidence needed to close |
| --- | --- | --- |
| Source and artwork | The owner selected MIT for Lit Loop’s original code and documentation. The old third-party logo collection was removed. The integration uses one OpenAI Blossom from the official kit. Thierry Charbonnel confirmed authorship of the Lit Loop icon and permits its use to identify the project. | Retain the Lit Loop artwork credit and applicable third-party notices. See the [rights review](rights.md) and [asset inventory](brand-symbols.md). |
| Repository visibility | The clean baseline uses native symbols and keeps the Lit Loop icon. Build 27 has been withdrawn. | Verify visible refs, releases, attachments and support contacts before publication. Existing external copies require separate handling. |
| Apple and OpenAI integration | The bridge offers tool calling, optional network serving, and cloud forwarding through an authenticated desktop endpoint. Provider permission and acceptable-use review remain open. | Review the accepted agreements for the intended users and countries, evaluate guardrails and human oversight in the actual exposed paths, and obtain clarification or narrow the feature if necessary. Document the decision separately from user-facing disclaimers. |
| Model terms | Reviewed the seven pinned catalog cards and linked upstream terms. Qwen VL 3B carries a research license that requires a separate grant for commercial use. | Decide whether Qwen VL 3B stays in the public catalog. Retain the applicable notices and license texts if weights are redistributed. See the [model inventory](privacy-and-models.md). |
| Binary distribution | The original build 36 app and DMG passed notarization and Gatekeeper. An earlier VirtualBuddy session confirmed first launch on that build. The shutdown changes are in a later Developer ID–signed QA build. | Notarize and test a quarantined first launch from the DMG built from the final release commit. See [release packaging](updates.md). |
| Dependency notices | Build 27 included zstd and speech-runtime notices but no combined inventory. The candidate includes notices collected from the main app and helper lockfiles. | Reproduce the notice file from the release revisions, review embedded and vendored components with file-level terms, and inspect the final archive. Check package resources such as bundled tokenizers, binary frameworks and privacy manifests independently. |
| Patent and name clearance | Source and binary review do not establish patentability, freedom to operate, or ownership of the Lit Loop name. | If relevant, decide on filing before disclosure. Ask counsel about claims, territories, name clearance and license compatibility. Keep the legal opinion and unpublished invention material private. |
| User support | Codex settings, model-server tokens and histories can contain sensitive information. | Provide a working private security contact or enable and test GitHub private reporting. Verify support, privacy and applicable consumer terms for the planned distribution. [Reporting instructions](../SECURITY.md) |

## Codex shutdown and reconnection

The Release suite passed 63 tests, with 11 skipped and zero failures. The shutdown tests used disposable Codex homes and verified restoration, explicit reconnection, preservation of later settings, retry after a damaged or missing receipt, and interruption of a request in progress. An isolated AppKit fixture also verified cancellation and an external quit request through the native delegate.

Build 39 keeps the shared picker and GPT available while Lit Loop is closed. The separate provider restores its previous settings on quit. [Connection recovery](codex-recovery.md)

On November 27, Release smoke tests on the signing Mac passed for the Apple Intelligence and Ollama shared picker and for Llama App model switching. Claude Code got the expected short answer through Apple Intelligence and Qwen3 4B. Qwen2.5 0.5B again produced an incorrect answer. These short prompts leave tool use unqualified. A real Codex desktop subagent still needs to pass on the candidate. [Codex desktop acceptance test](../README.md#build-and-verify)

## Build 39 QA candidate

The Developer ID–signed build passed the shutdown and reconnection acceptance test in VirtualBuddy on macOS 27.3 (`26C5047e`). Cancel kept Lit Loop and the picker running. Confirming Quit closed Lit Loop while ChatGPT kept the same process and model list. GPT answered and local requests asked to reopen Lit Loop. After reboot, Lit Loop stayed closed, the same picker answered, and GPT worked. Reopening Lit Loop served a Qwen request at the same address. Explicit Disconnect stopped the router and restored the original picker.

The Release suite passed 63 tests, with 13 skipped and zero failures. It included live GPT through the paused background router and local MLX inference. Qwen's arithmetic result varied in the guest. This test verifies routing and reconnection. The desktop tool delegation check and a clean Gatekeeper install of a notarized release artifact remain pending.

## Build 38 QA candidate

Build 38 was assembled from local commit `cdc6261` on top of the private release branch. All seven shutdown tests passed against that commit. The Developer ID signatures on the app and rehearsal DMG verified. The dependency notices matched the resolved sources, and OSV returned no findings for 35 locked revisions and two vendored revisions. Apple’s notarization tool could not locate the `LitLoop-notary` Keychain profile. [Notarization setup](updates.md#set-up-a-local-notarization-profile)

The VirtualBuddy guest on macOS 27.3 (`26C5047e`) verified that cancelling quit preserved the picker and that a confirmed quit closed the process and exact picker route and restored the previous Codex settings. After the guest reboot, GPT answered with Lit Loop closed, and explicit reconnection created a fresh route that returned a Qwen reply. A final quit restored the baseline again. Qwen’s arithmetic result varied. Lit Loop was already open at the first post-reboot check, so the run leaves restoration timing before its first post-reboot launch unverified.

## Build 36 dependency update

The app and embedded speech helper resolve Swift Crypto 5.2.0. Both use the same local Swift Transformers 1.4.0 and Swift Hugging Face 1.0.1 library sources with a manifest override. The bundled dependency notices record those revisions and the remaining resolved packages. [Dependency overrides](../Dependencies/README.md) · [Apple Swift Crypto 5.2.0](https://github.com/apple/swift-crypto/releases/tag/5.2.0)

## Build 35 desktop context follow-up

The graphical Codex picker reached the Apple Intelligence on-device context limit in a fresh chat on build 34. The captured text alone required 5,310 input tokens against a 4,096-token context. Build 35 retries an oversized fresh on-device request without the desktop feature guide or optional tools. It preserves the prompt and permission instructions and surfaces an overflow when the caller requires tools.

Build 35 is installed locally. Its regression suite recorded 53 passed, 15 skipped, and zero failures. The installed app completed the replay of the failed desktop request with the answer 95. The user confirmed that a fresh chat selected from the graphical Codex picker also returned 95. The build 35 distribution artifacts are pending. Build 34’s notarized artifacts remain staged.

## Build 34 notarized candidate

Lit Loop 1.2.0 (34) uses Apple Intelligence on-device. The PCC implementation is compiled only in the separate test configuration. The signed Release binary has no PCC entitlement or cloud model import. A scan of the staged source found no common credential patterns, and a scan of the final app found no builder home path. The pinned dependency notices matched the release bundle.

The full Xcode suite recorded 52 passed, 15 skipped, and zero failures. Three opt-in tests passed separately on the signing Mac. On-device Apple Intelligence and Qwen3 through Ollama answered in Codex using a disposable profile. An installed MLX model completed local inference and a shared-picker request. Llama App served an installed Qwen2.5 0.5B GGUF model through the shared picker. The deferred Qwen vision test remains pending.

The initial submission was rejected for development signing metadata. After signing all nine code items with Developer ID and secure timestamps, Apple accepted the app (submission 9f821326-da79-478c-befa-3425024146df) and DMG (submission b9b7971e-ad61-4440-928c-bbf13226e683) with zero issues. The stapled DMG includes the Finder background, drag arrow, and Applications shortcut. Gatekeeper accepted the DMG and the app in both distribution artifacts on the signing Mac.

| Artifact | SHA-256 |
| --- | --- |
| Lit-Loop-34.dmg | 389b3ad22c5f395735db6642279fd00dff5443e59e792d0bf7856175cf54fc27 |
| Lit-Loop-34.zip | 37ccfb7f08d9633e5e2c82b5ddd41cfdd926a7e22eecca83f7171c1190d2461a |

The verified artifacts and draft release notes are in the ignored .build/notarization/34 directory. A clean-Mac quarantined launch, the desktop acceptance check, and the review items above remain open. An anonymous Sparkle update depends on public release assets.

## Build 31 notarized candidate

Apple accepted the arm64 app (submission `e9c30c3d-632f-4a00-84b9-e344d799d810`) and the drag-to-Applications DMG (submission `936b3527-c26a-4829-a047-22bb4d55ba8c`). Both logs reported zero issues. The app and DMG have validated tickets. Gatekeeper accepted the DMG, the app on its read-only mount and the app extracted from the updater ZIP. Each packaged bundle matched all 206 entries in the signed export.

| Final artifact | SHA-256 |
| --- | --- |
| `Lit-Loop-31.dmg` | `34826f74693d31051ff84dcdae7abed0c6a763d4bae9203259642412efd4d2a1` |
| `Lit-Loop-31.zip` | `9616dc648c4aa9ba2aae6c392ebb9fb705d98ffc0e6081748d8110ad590bbb34` |

The public catalog and recommendations page serve the three pinned Qwen2.5 **Open in App** links. A click from the live catalog launched an isolated copy of build 31 in Chrome and installed the Qwen2.5 0.5B Instruct 4-bit weights with the expected SHA-256. The model-library suite passed 17 tests, with five skipped and zero failures. [Catalog](https://thierryc.github.io/lit-loop-site/apple-mlx-models.html) · [Pages deployment](https://github.com/thierryc/lit-loop-site/actions/runs/45659715473)

The app repository is private and the release is unpublished. A quarantined first launch on a clean supported Mac and an anonymous Sparkle update are pending.

## Build 30 installer verification

The 1.2.0 (30) rehearsal used a Developer ID export from a neutral checkout and derived-data directory. All nine nested Mach-O signatures verified. The signed export contained zero occurrences of the builder’s home path. The disk image mounted read-only with Lit Loop on the left and an Applications shortcut on the right. Its standard and Retina background rendered identically under Aqua and Dark Aqua. Finder copied the app to an isolated Applications folder with matching bundle contents and signature.

The rehearsal confirmed that the DMG and public ZIP packaging commands reject an unstapled app. The subsequent notarization used a fresh export of the working tree that includes the Apple MLX catalog menu item. The pinned Qwen vision test is deferred pending review of the upstream model terms. [Packaging and notarization](updates.md)

### Notarized candidate · 25 November 2026

Apple accepted the arm64 app (submission `50a86c21-ba66-4bfc-b8a7-c3e55967f52d`) and the signed drag-to-Applications DMG (submission `5f4be4ca-388b-4911-9506-8132adf157b1`). Both Apple logs reported zero issues. After stapling, Gatekeeper accepted the DMG, the standalone app, the app on the mounted DMG and the app extracted from the updater ZIP. All 206 entries in each packaged app matched the export, including symlink targets.

| Final artifact | SHA-256 |
| --- | --- |
| `Lit-Loop-30.dmg` | `c4e21862fa8acd7dfbc32edf9fbb167d99d71eecbcc9902afe5fb8162cf388ed` |
| `Lit-Loop-30.zip` | `ca4a1ec185653bded0a9581db758ffe9355f431e5ecd7076040e510938bed562` |

During the build 30 verification, the catalog URL returned HTTP 404. The build 31 verification above records the recovered site.

## Build 28 candidate verification

On the review Mac, 41 Xcode tests passed, eight were skipped and none failed. The run used the installed Codex executable, isolated test profiles, Apple Intelligence and two installed Qwen MLX models. It exercised the Responses bridge, model switching, the separate provider, the shared picker, the legacy restore path, and refusal to apply a recovery receipt to a different user config. These results were recorded before the artwork cleanup. After the cleanup, the Codex-enabled suite passed 37 tests with 12 skipped and zero failures. The rebuilt asset catalog retained the Lit Loop icon and menu mark and contained none of the ten removed logos.

The eight skipped tests cover live llama.cpp switching, the combined Apple/Ollama picker, signed-in GPT routing, a real Hugging Face link download and recovery, specialist model downloads, network speech inference and cancellation, Apple image/audio input, and the pinned vision model with two images. The public packaging check was also exercised on the original build 27 archive. It rejected that archive at ticket validation. A notarized clean-install test and an anonymous GitHub update are still outstanding.

## Technical evidence and remaining tests

- **Source and dependencies.** Scanned the 83 distinct Git blobs reachable in the two existing commits for common GitHub, AWS, OpenAI and private-key patterns. There were no matches. The build 27 ZIP had no matching credential/config filenames, model-weight files or test bundles in the filename check. These checks have limited coverage. Review new commits, binary metadata and private configuration before changing visibility.
- **Dependency advisories.** The two SwiftPM lockfiles contained 39 distinct public Git revisions. An OSV commit query returned no matching advisories on the review date. Repeat at release time and separately review vendored components, binary dependencies and platform advisories.
- **Routing and recovery.** The shared picker binds to loopback, generates a per-connection route, and forwards cloud requests with the client’s authentication. Standalone LAN serving binds to all IPv4 interfaces and uses cleartext HTTP. Confirm opt-in, token rotation, cloud/local separation, disconnect, and recovery from an interrupted write. Test managed profiles and missing or stale receipts with synthetic data. New recovery records bind the previous values to the original user configuration file.
- **Model lifecycle.** Check on-device availability with Apple Intelligence enabled and disabled, a too-large tool profile, a model refusal, an interrupted download, insufficient disk space, a disconnected model volume, two model switches and idle unload. Test speech and image inputs on hardware and OS versions that actually support them. Treat skipped live tests as outstanding for the supported feature they cover.
- **Installation and updates.** Verify a clean install, launch at login, standalone shutdown, update from an older signed client, current-version detection, rejection of a modified feed, and rollback/recovery without losing user settings. The public, credential-free GitHub update has yet to be tested. Once a public release is authorized, test the actual feed and asset on a Mac without a private repository token. Record the originating build, destination build, macOS version and result.
- **Verified evidence for build 27.** The uploaded archive’s SHA-256 was `9be635cd05fea319772a0b46e8552aedd544caf4283ffe67599f843ed968107d`. A valid Ed25519 or Developer ID signature proves a different property from Gatekeeper acceptance. Retain the notary submission ID, signing identity and release digest for the candidate you actually distribute.

Changing visibility and publishing the next build are separate owner decisions. [GitHub visibility consequences](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/managing-repository-settings/setting-repository-visibility) · [Apple notarization guidance](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
