# ShareShelf

[English](README.md)

ShareShelf 是一款为 macOS 15 和 iOS 18 及以上版本设计的 SwiftUI 文件浏览器。它通过加密 SMB 3 连接多台服务器，支持原生文件浏览、预览和媒体播放。

- **浏览与管理文件。** 自动发现共享，筛选和排序目录，新建、重命名、移动、复制或删除文件。在 macOS 上也可浏览本机个人目录，并将远程文件夹加入收藏。
- **预览与播放。** 支持 PDF、文本和图片预览，也可播放当前目录的音乐和视频。视频使用 libmpv 播放。在 macOS 上按空格切换预览栏，或双击文件单独打开。
- **本地缓存。** 自动缓存近期访问的文件。可以设置自动缓存上限，也可以手动缓存需要保留的文件。
- **界面语言。** 支持简体中文和英文，跟随系统或单独为应用设置的语言。服务器名、文件名和自定义收藏名按原样显示。

## 下载

从 [GitHub Releases 下载 Apple Silicon DMG](https://github.com/Hukeqing/ShareShelf/releases)。打开后将 ShareShelf 拖到「应用程序」。DMG 未做 Developer ID 签名或公证，从网上下载后，macOS 可能需要在「系统设置 → 隐私与安全性」中手动确认。iOS 版本通过 Xcode 构建。

## 连接服务器

1. 在侧栏底部选择「添加服务器」，填写显示名称及一个或多个含端口的 SMB 地址，按优先顺序排列。
2. 共享名称可留空，连接后自动发现。如果服务器禁止枚举共享，可在编辑服务器时手动填写。
3. 选择服务器并登录，按系统提示授予局域网权限。可以保存登录信息，下次通过设备验证解锁。

应用会并行检测各地址，并按照填写顺序连接第一个可用入口。登录信息、缓存和收藏保存在本机，并按服务器或账号隔离。

## 从源码构建

打开 `ShareShelf.xcodeproj`，选择 **ShareShelf** 方案和运行目标，可以是 **My Mac**、已安装的 iPhone 模拟器或已连接的 iPhone。真机运行需要在 **Signing & Capabilities** 中选择自己的开发团队。

项目使用[本地 AMSMB2 源码包](Vendor/AMSMB2/README.md)并固定 [MPVKit 1.0.0](https://github.com/mpvkit/MPVKit/tree/1.0.0)。首次构建需要联网解析 MPVKit。

```sh
xcodebuild -project ShareShelf.xcodeproj -scheme ShareShelf \
  -destination 'generic/platform=macOS' -derivedDataPath DerivedData/macOS build
```

如果默认开发工具目录指向 Command Line Tools，可在命令前设置 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`。

## 项目文档

- [仓库贡献指南（英文）](AGENTS.md)
- [发布指南](docs/zh-CN/RELEASING.md)
- [第三方声明](docs/zh-CN/THIRD_PARTY_NOTICES.md)

ShareShelf 自有源码采用 [GPL-3.0-only](LICENSE)。第三方组件保留各自的许可证。
