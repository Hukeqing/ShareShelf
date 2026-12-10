# ShareShelf 内嵌视频播放器设计

## 1. 方案

ShareShelf 保持原生 SwiftUI 界面、独立窗口、SMB 3 连接和缓存管理。视频增加一条 **libmpv + FFmpeg** 播放路径。AVPlayer 继续处理现有的原生兼容文件，扩展格式由内嵌播放器处理。两条路径都在 ShareShelf 窗口内播放。

远程视频复用 ShareShelf 已建立的 SMB 会话。对 libmpv 增加只监听回环地址的 **HTTP Range 网关**，把播放器的字节范围请求转换成现有的 SMB 读取。播放、跳转和字幕选择由本应用控制。

首个交付版本覆盖本地、已缓存和 SMB 按需播放，目标是让目前最常见的 MKV、WebM 和 TS 视频也能直接打开。先验证 SDR 和双端渲染。HDR、Dolby Vision、画中画和直通音频分别验证后再开放。

## 2. Soia 源码核查

本机是 Soia **0.2.0**，其安装包自带 **mpv v0.41.0**、FFmpeg、`libsoia_utils.dylib` 和 MoltenVK。查阅了 0.2.0 源码 `72d8806`、新版主分支 `f1dc877`，以及 Soia 的 mpv 构建仓库。用本机安装包的库，在 AppKit 宿主中关闭屏幕和音频输出，实测 H.264/MP4、HEVC/MKV、AV1/MKV、VP9/WebM 四个合成短视频均加载并播放到 EOF。这验证了该二进制的解码路径。硬解、画面颜色和网络性能需要各自的测试。

| 部分 | 源码事实 | 对 ShareShelf 的结论 |
|---|---|---|
| 播放控制 | Rust 创建并初始化 mpv 实例，事件线程向应用传递状态。macOS 通过 `soia_utils_create` 接收窗口或视图句柄。 | 用 Swift 封装 libmpv C API，让 SwiftUI 订阅状态。 |
| macOS 渲染 | 本机 Soia 的 mpv 二进制需要 `ra_ctx_vulkan_soia`，该符号由 `libsoia_utils.dylib` 提供。构建脚本给 mpv 添加了专用 Vulkan 后端。 | 该安装包是带宿主依赖的完整应用，选用可复现的独立 libmpv 构建做集成。 |
| SMB 0.2.0 | SMB 模块为播放生成 `smb://` 地址，应用已有 SMB 浏览能力。 | ShareShelf 继续统一管理已登录会话、端点选择及凭据。 |
| 新版 SMB | 播放源先解析到网络资源，再改写成回环 HTTP 地址。网关支持单范围、文件大小和可寻址流，并复用 SMB 文件句柄。新版还按协商的读大小做流水线。 | 采用同样的分层思路。首版复用当前范围读取，测出瓶颈后再决定是否改成持久句柄。 |
| 生命周期 | Soia 使用播放 generation 区分新旧加载，还根据渲染方式安排释放顺序。 | 每个 ShareShelf 视频会话独立持有引擎、读取和资源租约。切换时消费当前会话事件。 |

源码：[Soia 0.2.0 的播放器句柄](https://github.com/FengZeng/soia/blob/72d8806ac8130beb81d3df0b04e651689c044e07/src-tauri/src/mpv/handle.rs#L138) · [0.2.0 的 SMB 地址生成](https://github.com/FengZeng/soia/blob/72d8806ac8130beb81d3df0b04e651689c044e07/src-tauri/src/network/protocols/smb.rs#L337) · [新版播放源准备](https://github.com/FengZeng/soia/blob/f1dc877f5f1d38e83b4ab48c50d3d543391b05df/src-tauri/src/playback_source/load.rs#L162) · [新版 Range 网关](https://github.com/FengZeng/soia/blob/f1dc877f5f1d38e83b4ab48c50d3d543391b05df/src-tauri/src/media_gateway/mod.rs#L2666) · [Soia 的 mpv 构建补丁](https://github.com/FengZeng/mpv/blob/7c6b1a452610f7bdc51f5f353ffbc29f2debc46f/download.sh#L42)

## 3. 在 ShareShelf 中怎么呈现

| 入口 | 行为 |
|---|---|
| macOS 空格预览 | 仍在右侧显示，跟随文件列表选中项。视频读取期间可立即改选。关闭预览或切换选中项会停止旧会话。 |
| macOS 双击或右键打开 | 仍开独立窗口。主列表继续可操作，文件窗口一直播放打开的文件。 |
| iPhone、iPad 点按 | 仍使用独立的全屏查看页。关闭后回到当前目录。 |
| 播放控制 | 播放暂停、进度拖动、音量、全屏。显示实际缓冲状态，音轨或字幕有多个时提供选择。 |

首版验收至少包含 **MP4/MOV 的 H.264、HEVC，MKV 的 H.264、HEVC、AV1，WebM 的 VP9/AV1，以及 TS/M2TS 的 H.264/HEVC**。AVI、FLV 可纳入同一文件分类，实际支持以构建产物和样本为准。容器、视频编码、音频编码和字幕类型分别验证。字幕目标为内嵌 SRT/ASS 和本机或同目录 SRT/ASS，PGS 列入兼容性测试。设备能否硬解由实际流和驱动决定。Dolby Vision、音频直通、ISO 和 DRM 属于后续独立评估。

## 4. 代码和数据路径

```mermaid
flowchart TD
    UI["右侧预览 / 独立窗口 / iOS 查看页"] --> Session["VideoPlaybackSession"]
    Session --> Engine{"选择内嵌引擎"}
    Engine --> AV["AVPlayer + AVKit"]
    Engine --> MPV["libmpv + 原生渲染视图"]
    AV --> Native["本地文件或现有 SMBMediaLoader"]
    MPV --> Source{"播放来源"}
    Source --> Disk["本地文件 / 已缓存文件"]
    Source --> Range["回环 HTTP Range 网关"]
    Range --> SMB["现有 SMBService 范围读取"]
    Native --> SMB
```

### 视频入口和路由

- [FilePreview.swift](ShareShelf/FilePreview.swift) 的 `PreviewKind` 目前只把 MP4、M4V 和 MOV 识别为视频，`Playback` 直接创建 AVPlayer，macOS 用 AVPlayerView，iOS 用 VideoPlayer。保留文件打开入口，把视频分支交给新的 `VideoPlaybackSession`，图片、PDF 和音乐继续使用各自已有的路径。
- MP4、M4V、MOV 优先 AVPlayer。MKV、WebM、TS/M2TS 直接用 libmpv，省去一次失败探测。如果 AVPlayer 明确报容器、解码不支持，可对同一资源切一次 libmpv。网络中断、取消、文件不存在和权限错误走各自的错误反馈。第一个有效画面出现后遇到播放错误，保留重试入口和当前进度，避免最近发生的断流被掩盖。
- 视频源依次考虑本机授权 URL、已验证的缓存文件、当前在线 SMB 数据。缓存命中期间持有租约。路由使用完整的 `Location`、文件大小和修改时间，视频也采用与音频类似的版本匹配。目录快照信息不足时，在线先补版本信息，离线时只有能确认匹配的已缓存文件可播放。

### 内嵌引擎和渲染

Swift 封装只暴露打开、播放暂停、定位、速度、音量、选轨、关闭，以及可观察的播放快照。libmpv 的命令队列与渲染队列分开。用 `FILE_LOADED` 标记媒体已打开、`PLAYBACK_RESTART` 标记恢复播放，结合属性事件更新缓冲状态，由渲染端记录实际首帧，`END_FILE` 区分播放完成和错误。渲染从 API 提供的回调安排下一帧。事件和渲染回调只通知各自的队列，SwiftUI 在主线程读合并后的状态。关闭时先停读和停止事件投递，解除渲染回调后释放渲染上下文，再终止引擎并释放缓存租约。 [libmpv Client API](https://github.com/mpv-player/mpv/blob/master/include/mpv/client.h) · [渲染线程约束](https://github.com/mpv-player/mpv/blob/master/include/mpv/render.h)

**构建选型**：用 MPVKit 的 LGPL 构建做双端原型，固定版本及二进制校验值。它的包清单包含 macOS、iOS 和模拟器相关构建路径，仍需检查所选产物实际切片。项目也明确表示维护频率有限，Metal 路径依赖补丁。先验证它提供的 Apple 平台渲染入口，再决定是否锁定这套补丁并维护可复现的构建。独立的双端 OpenGL 路径可作为验证备选，软件渲染用来排查解码和颜色问题。上游公开 render API 列出 OpenGL、软件和 D3D11 后端，Metal 嵌入基于所选补丁和产物单独验证。 [MPVKit 文档及 Metal 说明](https://github.com/mpvkit/MPVKit#about-metal-support) · [依赖清单](https://github.com/mpvkit/MPVKit/blob/main/Package.swift) · [上游渲染后端](https://github.com/mpv-player/mpv/blob/master/include/mpv/render.h)

渲染画布通过 `NSViewRepresentable` 和 `UIViewRepresentable` 包装。macOS 单独测窗口缩放、Retina 和外接屏，iOS 真机测旋转、前后台、音频中断和硬解。优先试 VideoToolbox，在诊断中记录实际 `hwdec-current`、丢帧率和首帧时间。模拟器仅用来验证链接、生命周期和 UI。保留 AVPlayer 原本的系统能力。libmpv 路径的 HDR、画中画等需分别验收。 [mpv 硬解文档](https://mpv.io/manual/stable/#options-hwdec)

### SMB 网关和缓存

- 一次播放创建一个只读、短生命周期、随机令牌的本地资源。监听绑定回环地址和系统分配端口。libmpv 收到的地址只含令牌，令牌在应用内绑定已登录的 SMB 会话、版本和精确文件路径。macOS 当前只有出站网络权限，原型应验证回环监听所需的 `com.apple.security.network.server` entitlement。 [当前权限](ShareShelf/ShareShelf.entitlements) · [Apple 入站网络权限](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.network.server)
- 支持 GET、HEAD、单段 Range，包括开区间和尾部范围。返回正确的 `200`、`206`、`416`、`Content-Length` 和 `Content-Range`，以 64 位偏移处理超过 4 GiB 的视频。读取受发送背压约束。跳转时取消过时的读请求，关窗、切换文件或登出时及时撤销资源。日志只保留阶段、耗时、字节数及脱敏错误。
- 首版用 `SMBService.read(_:range:)` 拉取字节，沿用当前的地址列表、SMB 3 加密和重连。当前 AMSMB2 范围接口会按调用打开文件句柄，长视频或高往返时延可能有额外开销。按指标决定是否增加一条复用文件句柄的媒体读取通道，然后再测并发和较大的读取块。 [SMB 范围读取](ShareShelf/SMBService.swift) · [AMSMB2 范围实现](Vendor/AMSMB2/AMSMB2/AMSMB2.swift) · [Soia SMB 流水线](https://github.com/FengZeng/soia/blob/f1dc877f5f1d38e83b4ab48c50d3d543391b05df/src-tauri/src/network/protocols/smb.rs#L475)
- 默认用流式缓冲。视频继续采用现有的缓存策略，已完成的手动缓存可直接播放。若流式路径不可用，可选择完整下载后播放，并遵守现有的整文件预览下载上限。网关的按需读取与整文件下载上限独立。 [现有缓存策略](ShareShelf/PreviewCache.swift)
- 回环监听如不适合目标分发，可改用 libmpv 的 `mpv_stream_cb_add_ro`。该路径省去监听端口，但读取、跳转和关闭为同步 C 回调，必须有独立调度、可取消的等待读取和清晰的资源生命周期。回调内直接调用同一个 libmpv 实例会造成死锁，第一轮优先验证更易与 Swift 异步 SMB 接合的 HTTP 路径。 [libmpv 自定义流 API](https://github.com/mpv-player/mpv/blob/master/include/mpv/stream_cb.h)

### 依赖和发行

Soia 应用源码为 GPL-3.0-only。本方案以公开的 libmpv C API 和独立实现的 Swift 界面接入。原型选用 LGPL 构建。正式打包前登记 mpv、FFmpeg、libass 等组件的版本、构建选项和许可，确认目标分发方式下需要的源码、声明与替换或重新链接安排。iOS 签名和 App Store 分发单独核对。ShareShelf 已有 SMB 客户端，播放依赖无需额外启用 Samba 变体。 [Soia 许可证](https://github.com/FengZeng/soia/blob/main/LICENSE) · [mpv LGPL 构建说明](https://github.com/mpv-player/mpv/blob/master/Copyright) · [FFmpeg 发行说明](https://ffmpeg.org/legal.html) · [App Store 审核指南](https://developer.apple.com/app-store/review/guidelines/)

## 5. 实施与验收

| 顺序 | 可验证的产物 | 验收 |
|---|---|---|
| 1. 双端技术原型 | 独立 Xcode 测试目标，接入候选 libmpv，使用合成短片。 | macOS 目标、iOS 模拟器可链接，iPhone 真机能渲染和输出音频。记录 SDR、硬解、缩放、切后台和关闭表现。 |
| 2. 内嵌视频 | 现有三种入口接入视频会话，完成 AVPlayer 与 libmpv 路由。 | 本机和已缓存样本可播，首帧、拖动、选轨、窗口独立性和关闭后的资源释放通过。 |
| 3. SMB 按需播放 | 复用现有会话的 Range 网关，接入加载、重试和进度反馈。 | 弱网、前后跳转、超 4 GiB、MP4 尾部索引、MKV 多轨、网络切换、提前关窗、清缓存和同名异目录用例通过。无残留流与缓存租约。 |
| 4. 验收和分发 | 双端格式矩阵、依赖清单、签名构建和诊断数据。 | 以现有 AVPlayer 同一样本作基线。建议初始目标为本地 1080p 首帧 p95 ≤ 1 秒、已连接且稳定局域网 1080p p95 ≤ 2 秒。阈值在首次真机测量后校准。大文件播放时内存随缓冲预算稳定，关窗后回落。 |

验收使用合成文件和测试共享。对同名、同大小、不同内容的两个文件交替播放，分别核对画面和声音，防止复用错误的数据。4K、10-bit、软件回退、外挂字幕和音频打断单独记录，避免把安装包具备某个解码器当作真机验收结果。此次工作交付设计和本机 Soia 的解码验证。ShareShelf 的双端原型和 SMB 性能数据属于后续开发阶段。
