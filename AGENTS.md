# Repository Guidelines

## Project Structure

`ShareShelf/` contains the SwiftUI application, browser state, SMB service, cache, and media players. Image assets live in `ShareShelf/Assets.xcassets`. Open `ShareShelf.xcodeproj` in Xcode. The local `Vendor/AMSMB2/` package provides SMB support; MPVKit supplies video playback. Public documentation starts at `README.md`, with Simplified Chinese translations linked from the English originals. Keep internal design documents and mockups out of Git.

## Build and Development

- `open ShareShelf.xcodeproj` opens the project in Xcode.
- `xcodebuild -project ShareShelf.xcodeproj -scheme ShareShelf -destination 'generic/platform=macOS' -derivedDataPath DerivedData/macOS build` builds for macOS.
- Replace the destination with `generic/platform=iOS` to build for iOS; device builds require appropriate signing.

The first build may need network access to resolve package dependencies. Keep generated build files out of source control.

## Coding Style

Use four-space indentation and follow the existing Swift and SwiftUI conventions. Name types in `UpperCamelCase` and properties and functions in `lowerCamelCase`. Keep platform-specific code behind `#if os(macOS)` or `#if os(iOS)`. Place file browsing state in `BrowserModel`, SMB operations in `SMBService`, and media-specific behavior in the relevant player files.

## Localization

Use localizable SwiftUI literals or `String(localized:)` for user-facing copy. Add translations to `ShareShelf/Localizable.xcstrings` and permission text to `ShareShelf/InfoPlist.xcstrings`. Use interpolation and plural rules for dynamic messages.

## Testing

No dedicated test target is currently present. Build the affected platforms and manually exercise changed flows, including connection errors and both local and SMB file operations when relevant. Verify media playback and independent windows after player changes. Add focused tests when introducing testable logic or a test target.

## Contributions and Security

Describe the problem, behavior change, and verification in pull requests; include screenshots or recordings for interface changes. Use concise, imperative commit subjects. Never commit server addresses, credentials, private media, or local build settings. Store credentials using the existing Keychain mechanisms.
