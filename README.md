# ShareShelf

[简体中文](README.zh-CN.md)

ShareShelf is a SwiftUI file browser for SMB shares on macOS 15 and iOS 18 or later. It connects to multiple servers over encrypted SMB 3 and provides native file browsing, previews, and media playback.

- **Browse and manage files.** Discover shares, filter and sort folders, and create, rename, move, copy, or delete items. On macOS, browse your local home folder and save remote folders as favorites.
- **Preview and play media.** Preview PDFs, text, and images. Play audio and video from the current folder, with video handled by libmpv. On macOS, press Space to toggle the preview pane or double-click a file to open it separately.
- **Keep files available locally.** ShareShelf caches recently accessed files. You can set the automatic cache limit and keep selected files in the manual cache.
- **Choose your language.** The interface supports English and Simplified Chinese and follows the system or per-app language setting. Server names, filenames, and custom favorite names appear as entered.

## Download

Get the [Apple Silicon DMG from GitHub Releases](https://github.com/Hukeqing/ShareShelf/releases). Open it and drag ShareShelf into Applications. The DMG has no Developer ID signature or notarization ticket, so macOS may ask you to approve it under **System Settings → Privacy & Security**. Build the iOS app in Xcode.

## Connect to a server

1. Choose **Add Server** at the bottom of the sidebar. Enter a display name and one or more SMB addresses with their ports, in priority order.
2. Leave share names blank to discover shares after connecting. If your server blocks discovery, edit the server and enter the names manually.
3. Select the server and sign in. If prompted, allow local network access. You can save your login for later device authentication.

ShareShelf probes addresses in parallel and uses the first available one in the configured order. Saved logins, caches, and favorites are kept locally and scoped to their server or account as appropriate.

## Build from source

Open `ShareShelf.xcodeproj` and select the **ShareShelf** scheme. Choose **My Mac**, an installed iPhone simulator, or a connected iPhone. Select your development team under **Signing & Capabilities** to run on an iPhone.

The project uses a [vendored AMSMB2 package](Vendor/AMSMB2/README.md) and pins [MPVKit 1.0.0](https://github.com/mpvkit/MPVKit/tree/1.0.0). The first build needs network access to resolve MPVKit.

```sh
xcodebuild -project ShareShelf.xcodeproj -scheme ShareShelf \
  -destination 'generic/platform=macOS' -derivedDataPath DerivedData/macOS build
```

If `xcodebuild` resolves to Command Line Tools, set `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` for the command.

## Project documentation

- [Repository guidelines](AGENTS.md)
- [Release guide](RELEASING.md)
- [Third-party notices](THIRD_PARTY_NOTICES.md)

ShareShelf's own source code is licensed under [GPL-3.0-only](LICENSE). Third-party components retain their respective licenses.
