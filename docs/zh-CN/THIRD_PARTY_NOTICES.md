# 第三方声明

[English](../../THIRD_PARTY_NOTICES.md)

ShareShelf 的许可证适用于自有代码。第三方组件保留原有版权及许可条款。

| 组件 | 源码和许可证 |
| --- | --- |
| AMSMB2 4.0.3 | [锁定的上游提交](https://github.com/amosavian/AMSMB2/tree/1726aaaf7adf63d7d1d2a0c5d1b0e635028215c0)、[本地源码和修改记录](../../Vendor/AMSMB2/README.md)、[许可证](../../Vendor/AMSMB2/LICENSE)。 |
| libsmb2 | 随锁定的 AMSMB2 源码分发。参见 [COPYING](../../Vendor/AMSMB2/Dependencies/libsmb2/COPYING) 和 [LGPL 2.1](../../Vendor/AMSMB2/Dependencies/libsmb2/LICENCE-LGPL-2.1.txt)。 |
| MPVKit 1.0.0 | [锁定的上游提交](https://github.com/mpvkit/MPVKit/tree/288527dffbc6d3e63cce147fc7b520c64a791603)、[LGPL 3.0](../../LICENSES/MPVKit-LGPL-3.0.txt)。Xcode 使用普通的 `MPVKit` 产品，[依赖清单](https://github.com/mpvkit/MPVKit/blob/288527dffbc6d3e63cce147fc7b520c64a791603/Package.swift)锁定依赖压缩包及校验值。 |
| libmpv 和 FFmpeg | 锁定版本的 MPVKit 使用 mpv v0.41.0 和 FFmpeg n8.1.2。[构建脚本和补丁](https://github.com/mpvkit/MPVKit/tree/288527dffbc6d3e63cce147fc7b520c64a791603/Sources/BuildScripts)列出了参数和依赖来源。 |

源码包包含 ShareShelf 和 SMB 依赖源码。SwiftPM 单独获取 MPVKit 二进制依赖。分发安装包所需的对应源码和重新链接材料见[发布指南](RELEASING.md)。
