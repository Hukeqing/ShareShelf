# Releasing ShareShelf

[简体中文](docs/zh-CN/RELEASING.md)

## Source release

Create the first public commit from the reviewed source tree. If importing an existing Git repository, scan all commits, tags and branches planned for publication for private endpoint values and credentials before pushing. Review the tracked file list separately. Exclude local Xcode state, provisioning profiles, private configuration, crash reports, and build products. Retain the shared Xcode scheme and `Package.resolved`.

Include the root license and [third-party notices](THIRD_PARTY_NOTICES.md). Build the source snapshot for both platforms using Xcode. Check that the app bundle contains `PrivacyInfo.xcprivacy`. Test SMB share discovery, the explicit-share fallback, and saved-login deletion with an accessible test server and a disposable account.

The privacy manifest declares preferences, file timestamps and disk space checks. The app contacts the SMB servers configured by the user. Server profiles and favorites are kept locally, and saved passwords use the platform's protected credential storage. Recheck the privacy disclosure and required-reason APIs for the exact application and dependencies you intend to submit.

## Application binaries

The automated DMG uses the same Xcode build settings as the local Apple Silicon package. It has no Developer ID signature or notarization ticket. A Mac that downloads it may require the user to approve the app in Privacy & Security. GitHub generates the repository source archives from the version tag.

Make the native libraries' corresponding source, applicable license notices and build or relink materials available before distributing any binary, regardless of signing. Use the pinned manifests and build scripts in [third-party notices](THIRD_PARTY_NOTICES.md) to identify the revisions, build flags and patches. The macOS build statically links libmpv. Verify the relink materials for the linked version rather than relying on a link to the prebuilt framework.

## GitHub Actions DMG releases

The [macOS release workflow](.github/workflows/release-macos.yml) follows Kieps' release command. Put a standalone `/release v0.1.0` line in the merge or squash commit message that lands on `main`. Use one command per commit and three numeric version components. Ordinary merges skip packaging. Enable branch protection so releases are triggered through reviewed merges.

After the arm64 build and DMG verification succeed, the workflow creates the tag on the exact merged commit, uploads the Apple Silicon DMG to a draft, and publishes it. It uses the repository's automatic `GITHUB_TOKEN` with `contents: write` in the release job. No Apple credentials or release environment are needed.

If publishing fails midway, rerun the same Actions run to recover the draft. A published release is left intact, and a tag already pointing at another commit blocks publication. If a tag ruleset is enabled, allow the workflow to create the matching release tags.
