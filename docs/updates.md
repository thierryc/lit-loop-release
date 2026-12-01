# GitHub updates

By default, Lit Loop checks daily for updates through Sparkle and downloads and installs them automatically. Use **Settings → Software updates** to turn off automatic installation, change automatic checks, or check immediately. The app menu also includes **Check for Updates…**. Each update needs a higher integer build number. Sparkle verifies the signed feed and the Ed25519 signature of the archive.

## Update availability

The updater reads the signed feed from the default branch of `thierryc/lit-loop-release` and downloads release archives from GitHub. Both must be publicly accessible. While the repository is private, testers can download a release they have access to from GitHub and install it manually. Build 28 and earlier point to the previous repository and also need a manual upgrade.

If you saved a token in an earlier build, you can remove the `studio.litsquare.LitLocalLoop.github-updates` item from Keychain Access. The current updater uses anonymous requests.

## Publish an update

The Sparkle key belongs to the macOS Keychain account `studio.litsquare.LitLocalLoop`. Back it up securely using Sparkle’s key-management tools. Ship only its public key. The Release configuration uses Lit Loop’s Developer ID for the app, embedded Sparkle framework and speech helper. Notarize and staple the release app before packaging it for public distribution.

1. Increment `CURRENT_PROJECT_VERSION` in `project.yml`. Regenerate the project with XcodeGen, build the Release scheme and run its tests.
2. Set `tools` to the `bin` directory from the pinned Sparkle release. Run `python3 Support/update_release.py --tools "$tools" pack "/path/to/Lit Loop.app" /tmp/lit-loop-release`. The script checks the app signature, signing identity and feed configuration.
3. Push the source commit. Create a GitHub release for that commit in `thierryc/lit-loop-release` and attach the generated ZIP. When using `gh release create`, pass `--repo thierryc/lit-loop-release` explicitly. Use a unique tag and archive for every build. Get the numeric ZIP asset ID with `gh api repos/thierryc/lit-loop-release/releases/tags/TAG --jq '.assets[] | [.name, .id]'`.
4. Run `python3 Support/update_release.py --tools "$tools" feed --release-tag TAG /tmp/lit-loop-release/Lit-Loop-BUILD.zip ASSET_ID appcast.xml`. This signs and verifies the ZIP and the XML feed. Check that the enclosure uses the published release’s direct ZIP URL and that an anonymous download matches the signed archive. Review the build number, then commit and push `appcast.xml` to the default branch. Publishing the feed advertises this build to installed clients. Keep the previous GitHub assets available for downloads already in progress.

A draft release can be used for staging. Publish the release before advancing the feed so testers can access its asset. While the repository is private, its source, releases and feed require repository access.

## Public distribution

Run the notice inventory against the resolved checkouts from the main target and the helper before packaging. `--check` compares the pinned sources with the committed resource. Omit that flag to regenerate after updating dependencies.

```sh
python3 Support/dependency_notices.py "$APP_CHECKOUTS" .build/Audio/SourcePackages/checkouts --check
```

The two Xcode projects share local Hugging Face package manifests that pin a patched Swift Crypto version. See [Dependency overrides](../Dependencies/README.md) for the upstream revisions and the reason for the overrides.

Build a clean Release product without XCTest plug-ins. Sign with Developer ID and a secure timestamp. Submit the signed distribution archive with `xcrun notarytool submit` using the maintainer’s Keychain profile. Wait for **Accepted**, staple the ticket to the app with `xcrun stapler staple`, then package the stapled product. Use the public packaging mode for this step.

```sh
python3 Support/update_release.py --tools "$tools" pack --public "/path/to/Lit Loop.app" /tmp/lit-loop-release
```

The public check validates the staple, Gatekeeper assessment and bundled MIT and dependency notices before it writes a ZIP. Upload that final ZIP and sign the feed using the published GitHub release tag and asset ID. Changing the ZIP after signing invalidates the feed’s archive signature. Keep private credentials in Keychain. [Release review](release-readiness.md) · [Apple’s notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)

## Set up a local notarization profile

A profile is a name for credentials in the maintainer’s macOS Keychain. Sign in to your Apple Account and generate an app-specific password in **Sign-In and Security → App-Specific Passwords**. In Terminal, substitute your developer account email and team ID. Paste the app-specific password only when Terminal prompts for it.

```sh
xcrun notarytool store-credentials "LitLoop-notary" --apple-id "YOUR_APPLE_ID_EMAIL" --team-id "YOUR_TEAM_ID"
xcrun notarytool history --keychain-profile "LitLoop-notary"
```

The first command validates the credentials and saves them locally. The second checks access without submitting software. A release operator on the same Mac needs only the profile name. [Apple’s app-specific password instructions](https://support.apple.com/en-us/102654)

## Private Cloud Compute test build

This configuration is reserved for future Private Cloud Compute testing. The Release configuration uses Apple Intelligence on this Mac.

Request the managed entitlement for team **N9U29A4T8J** and the macOS App ID **studio.litsquare.LitLocalLoop**. After Apple grants access, install a macOS development profile for that App ID and the registered test Mac. The profile must include `com.apple.developer.private-cloud-compute` and cover the Apple Development certificate used to sign the build. The test Mac needs macOS 27 or later and Apple Intelligence. [Request access from Apple](https://developer.apple.com/private-cloud-compute/) · [Create a development profile](https://developer.apple.com/help/account/provisioning-profiles/create-a-development-provisioning-profile/)

Set `pcc_profile` to the profile’s display name and run this from the repository.

```sh
xcodebuild -project 'Lit Loop.xcodeproj' -scheme 'Lit Loop' \
  -configuration 'PCC Test' -destination 'platform=macOS,arch=arm64' \
  LIT_LOOP_PCC_PROFILE="$pcc_profile" build
```

Run the overflow test with the same profile. It sends a synthetic prompt to Apple to check that a request above the on-device limit succeeds with Private Cloud Compute.

```sh
TEST_RUNNER_LIT_LOOP_LIVE_PCC=1 xcodebuild -project 'Lit Loop.xcodeproj' \
  -scheme 'Lit Loop' -configuration 'PCC Test' -destination 'platform=macOS,arch=arm64' \
  LIT_LOOP_PCC_PROFILE="$pcc_profile" ENABLE_TESTABILITY=YES \
  -only-testing:'Lit Loop Tests/NativeResponseInputTests/testLivePrivateCloudComputeOverflow' test
```

## Drag-to-Applications installer

The DMG is the download for a first installation. When it opens in Finder, drag **Lit Loop** along the arrow to **Applications**, eject the disk image, and open Lit Loop from Applications. The disk image includes a **Read Me** with the app’s experimental-use notice, model-license guidance, and full MIT License. The updater uses the separately signed ZIP.

Build the installer on macOS with Xcode and a Developer ID export. Set `tools` to Sparkle’s pinned bin directory as above. Install the packaging dependencies in a virtual environment. The installer artwork is rendered at standard and Retina resolution during packaging.

```sh
python3 -m venv .build/dmg-tools
.build/dmg-tools/bin/python -m pip install dmgbuild==1.6.7 ds_store==1.3.4 mac_alias==2.2.4
.build/dmg-tools/bin/python Support/update_release.py --tools "$tools" dmg "/path/to/Lit Loop.app" .build/distribution
```

The command checks the app’s staple and Gatekeeper assessment, verifies the Finder layout and embedded app on a read-only mount, then signs the image. For a local trial before notarization, add `--rehearsal` after `dmg`. Trial filenames end in `-rehearsal.dmg`.

For the official image, pass the signed DMG to Apple. After the submission reports **Accepted**, staple and check the exact file before uploading it.

```sh
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl --assess --type open --context context:primary-signature --verbose=4 "$DMG"
shasum -a 256 "$DMG"
```

Use a neutral path for the release checkout and derived data, including SwiftPM checkouts and the nested audio project’s build directory. Some dependencies embed absolute compiler input paths. Inspect the exported Mach-O binaries for personal paths before submitting them.
