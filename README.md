# ShareShelf

ShareShelf 是一款面向 macOS 15 和 iOS 18 及以上版本的 SwiftUI SMB 文件客户端。支持用户配置的服务器与共享、目录筛选与排序、新建文件夹、同一共享内移动、删除，以及 PDF、TXT 和图片预览。视频由 libmpv 播放。

## 视频播放

在 macOS 选中视频后按空格，右侧会显示时长、分辨率和编码等信息。双击视频打开独立播放器。iOS 点按视频即可打开播放器。

播放器支持 ← / → 跳转 15 秒、拖动进度条、切换内嵌视频轨道、音轨和字幕，以及从播放队列切换同目录视频。右上角显示已写入的本地缓存比例，超出自动缓存上限时显示流式缓冲状态。播放队列里的「自动播放下一集」默认关闭。

## 配置服务器

从侧栏底部添加服务器，填写显示名称和一个或多个按优先级排列的 SMB 地址（含端口）。共享名称可留空，应用登录后会自动发现共享。如果服务器禁止列出共享，可右键编辑服务器并手动填写共享名称。应用会并行检测地址并连接首个可用入口；仅使用加密 SMB 3。可登记并同时保持多个服务器连接。

每个服务器的设置保存在本机，密码使用设备验证保护的现有登录存储方式。缓存和收藏按服务器及账号隔离。旧版构建配置不再读取；升级后请重新添加服务器并登录。

## 在 Xcode 中运行

1. 打开 `ShareShelf.xcodeproj`，选择 `ShareShelf` 方案。工程使用 [本地 AMSMB2 源码包](Vendor/AMSMB2/README.md)。首次构建会下载固定版本的 [MPVKit 1.0.0](https://github.com/mpvkit/MPVKit/tree/1.0.0)。
2. 运行目标选择 `My Mac`、已安装的 iPhone 模拟器或已连接的 iPhone。真机安装需要在 **Signing & Capabilities** 中选择自己的开发团队。
3. 运行后选择可访问的共享入口并登录。若系统提示局域网权限，请按你的网络环境授权。

本机默认开发者目录指向 Command Line Tools 时，可以在命令前指定完整 Xcode 路径。

```sh
DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer" \
  xcodebuild -project ShareShelf.xcodeproj -scheme ShareShelf \
  -destination 'generic/platform=macOS' -derivedDataPath DerivedData/macOS build
```

视频预览优先按需读取，播放器打开失败时可选择「下载后播放」。预览下载上限为 TXT 4 MiB、PDF 与图片 128 MiB、视频 4 GiB。删除需要确认，支持文件和空目录。

## 许可证

ShareShelf 自有源码采用 [GPL-3.0-only](LICENSE)。第三方组件按各自条款分发，详见[第三方声明](THIRD_PARTY_NOTICES.md)。[发布说明](RELEASING.md)区分源码发布和签名安装包。
