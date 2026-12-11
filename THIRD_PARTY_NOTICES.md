# Third-party notices

[简体中文](docs/zh-CN/THIRD_PARTY_NOTICES.md)

ShareShelf's license applies to its own code. Third-party files retain their original copyright and license terms.

| Component | Source and notices |
| --- | --- |
| AMSMB2 4.0.3 | [Pinned upstream commit](https://github.com/amosavian/AMSMB2/tree/1726aaaf7adf63d7d1d2a0c5d1b0e635028215c0). See the [local source and modifications](Vendor/AMSMB2/README.md) and [vendored license](Vendor/AMSMB2/LICENSE). |
| libsmb2 | Bundled in the pinned AMSMB2 snapshot. See [COPYING](Vendor/AMSMB2/Dependencies/libsmb2/COPYING) and [LGPL 2.1](Vendor/AMSMB2/Dependencies/libsmb2/LICENCE-LGPL-2.1.txt). |
| MPVKit 1.0.0 | [Pinned upstream commit](https://github.com/mpvkit/MPVKit/tree/288527dffbc6d3e63cce147fc7b520c64a791603) and [LGPL 3.0 text](LICENSES/MPVKit-LGPL-3.0.txt). Xcode selects the ordinary `MPVKit` product. Its [manifest](https://github.com/mpvkit/MPVKit/blob/288527dffbc6d3e63cce147fc7b520c64a791603/Package.swift) pins the dependency archives and checksums. |
| libmpv and FFmpeg | The pinned MPVKit build declares mpv v0.41.0 and FFmpeg n8.1.2. See its [build scripts and patches](https://github.com/mpvkit/MPVKit/tree/288527dffbc6d3e63cce147fc7b520c64a791603/Sources/BuildScripts) for flags, dependency release tags and sources. |

The source release includes the ShareShelf and vendored SMB sources. SwiftPM fetches the MPVKit binary dependencies separately. See [release instructions](RELEASING.md) for the additional materials needed when redistributing an application binary.
