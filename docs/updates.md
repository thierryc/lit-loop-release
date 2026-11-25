# GitHub updates

Lit Loop checks for updates daily through Sparkle. Use **Settings → Software updates** to check immediately, change the schedule preference, or enable automatic installation. The app menu also includes **Check for Updates…**. Each update needs a higher integer build number. Sparkle verifies the signed feed and the Ed25519 signature of the archive.

## Private testing

Give testers read access to `thierryc/lit-loop-release`. Under **Private GitHub access**, each tester can save a fine-grained GitHub token limited to this repository with **Contents → Read-only**. The token lives in that user’s Keychain. The app reads the signed feed through the GitHub Contents API and downloads the ZIP from the GitHub Releases API. The signed feed is served to Sparkle on a random loopback port because GitHub and Sparkle request different XML media types.

Build 28 and earlier check the previous repository. Install a build targeting the new repository manually once, then configure a token for the new repository if private update access is needed.

After the repository becomes public, testers can remove their token. New installations use the public raw feed without credentials. Both paths follow the repository’s default branch.

## Publish an update

The Sparkle key belongs to the macOS Keychain account `studio.litsquare.LitLocalLoop`. Back it up securely using Sparkle’s key-management tools. Ship only its public key. The Release configuration uses Lit Loop’s Developer ID for the app, embedded Sparkle framework and speech helper. Notarize and staple the release app before packaging it for public distribution.

1. Increment `CURRENT_PROJECT_VERSION` in `project.yml`. Regenerate the project with XcodeGen, build the Release scheme and run its tests.
2. Set `tools` to the `bin` directory from the pinned Sparkle release. Run `python3 Support/update_release.py --tools "$tools" pack "/path/to/Lit Loop.app" /tmp/lit-loop-release`. The script checks the app signature, signing identity and feed configuration.
3. Push the source commit. Create a GitHub release for that commit in `thierryc/lit-loop-release` and attach the generated ZIP. When using `gh release create`, pass `--repo thierryc/lit-loop-release` explicitly. Use a unique tag and archive for every build. Get the numeric ZIP asset ID with `gh api repos/thierryc/lit-loop-release/releases/tags/TAG --jq '.assets[] | [.name, .id]'`.
4. Run `python3 Support/update_release.py --tools "$tools" feed /tmp/lit-loop-release/Lit-Loop-BUILD.zip ASSET_ID appcast.xml`. This signs and verifies the ZIP and the XML feed. Review the build number, then commit and push `appcast.xml` to the default branch. Publishing the feed advertises this build to installed clients. Keep the previous GitHub assets available for downloads already in progress.

A draft release can be used for staging. Publish the release before advancing the feed so testers can access its asset. While the repository is private, its source, releases and feed require repository access.

## Public distribution

Run the notice inventory against the resolved checkouts from the main target and the helper before packaging. `--check` compares the pinned sources with the committed resource. Omit that flag to regenerate after updating dependencies.

```sh
python3 Support/dependency_notices.py "$APP_CHECKOUTS" .build/Audio/SourcePackages/checkouts --check
```

Build a clean Release product without XCTest plug-ins. Sign with Developer ID and a secure timestamp. Submit the signed distribution archive with `xcrun notarytool submit` using the maintainer’s Keychain profile. Wait for **Accepted**, staple the ticket to the app with `xcrun stapler staple`, then package the stapled product. Use the public packaging mode for this step.

```sh
python3 Support/update_release.py --tools "$tools" pack --public "/path/to/Lit Loop.app" /tmp/lit-loop-release
```

The public check validates the staple, Gatekeeper assessment and bundled MIT and dependency notices before it writes a ZIP. Upload that final ZIP and sign the feed for its actual GitHub asset ID. Changing the ZIP after signing invalidates the feed’s archive signature. Keep private credentials in Keychain. [Release review](release-readiness.md) · [Apple’s notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)
