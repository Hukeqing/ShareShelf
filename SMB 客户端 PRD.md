# SMB 文件客户端产品需求文档

> 历史设计稿，记录首版方案。当前版本从应用侧栏配置服务器，支持多服务器和共享自动发现。运行及发布说明以 [README](README.md) 为准。

**版本** v0.1 · 设计评审稿　　**日期** 2026-11-29　　**产品工作名** ShareShelf

## 1. 产品目标

为个人和家庭提供一个 Swift 原生文件客户端。在 Mac 和 iPhone 上打开同一台 SMB 服务器，快速进入常用共享、整理文件，并直接查看 PDF、TXT、图片和视频。首版优先改善目录切换与滚动的流畅度，让常用操作在当前目录内可达。

客户端采用「一个固定服务器地址、多个预置入口」的使用方式。预置入口可以是独立共享，也可以是共享下的目录。服务器域名、端口和入口映射需要针对实际接入环境确认，本文统一使用示例值。

| 使用场景 | 首版体验 |
| --- | --- |
| 在 iPhone 上打开家庭资料 | 首次登录后，打开 App 即可看到预置入口。进入文件夹后点按文件，直接查看。 |
| 在 Mac 上归档一批文件 | 在目录中多选文件，新建目标文件夹，确认移动，并在原目录看到操作结果。 |
| 浏览影音目录 | 优先呈现名称、大小和修改时间。打开视频后显示系统播放器，支持暂停和拖动进度条。 |

## 2. 首版范围

| 优先级 | 范围 |
| --- | --- |
| P0 · 首版交付 | 固定域名与预置入口、登录及记住凭据、目录浏览及刷新、当前目录筛选和排序、新建文件夹、同一共享内移动、删除、四类只读预览。支持文件与文件夹的单选及多选操作。 |
| P1 · 后续评估 | 重命名、从本机上传、导出到系统、图片网格、跨共享复制或移动、离线可用文件、各类型的专用浏览体验。 |

首版拟定最低系统为 **iOS 18、macOS 15**。第一批验收设备为 iPhone 和 Mac，iPad 独立布局留待评估。中文为首版界面语言。两个客户端共用连接配置格式及交互规则，各自在本机登录，远程文件状态由 SMB 服务器维护。

## 3. 双端界面与视觉

![ShareShelf 概念图：左侧是 macOS 的共享侧栏、文件列表和预览区域，右侧是 iPhone 的文件列表。](assets/shareshelf-concept.png)

*图 1 · 浏览与预览概念稿。画面用英文示例展示布局，正式文案、动作入口与触发方式以本文为准。*

两个平台共享「选择位置 → 浏览目录 → 操作或预览 → 返回原目录」的导航模型。Mac 通过分栏同时保留路径、列表和预览上下文，iPhone 逐层进入，让列表和预览各自使用完整屏幕。

| 界面 | macOS | iPhone |
| --- | --- | --- |
| 共享入口 | 左侧栏显示预置入口、收藏和连接状态。右键文件夹可添加到收藏，点击收藏直接打开该文件夹。 | 首屏为「共享位置」列表。连接状态放在标题下方或相应入口旁。 |
| 文件浏览 | 顶部工具栏放「新建文件夹」、筛选和刷新。面包屑可回到上级，列表显示名称、修改时间和大小。双击打开，右键显示操作菜单。 | 导航栈保留上一级返回入口。顶部「···」包含新建、排序和选择，文件行长按也可打开操作菜单。下拉刷新。 |
| 多选操作 | 使用系统多选方式。菜单展示「移动到…」「删除」。 | 「选择」进入多选，底部工具栏展示「移动到…」「删除」。删除前可以检查选中数量。 |
| 文件预览 | 双击文件，或选中后按空格键、点击工具栏的「预览」。PDF、TXT 和图片在可关闭的侧栏显示，视频进入独立播放视图。 | 点按文件进入原生预览，关闭后恢复原目录、筛选和滚动位置。 |

**视觉语言。** 采用系统字体、SF Symbols、浅灰蓝侧栏、细分隔线和低饱和靛蓝强调色。浅色模式参考 `#364EC8`（强调）、`#F3F5FA`（侧栏）、`#FFFFFF`（内容）和 `#161D30`（文本）。深色模式使用系统语义颜色调校对比度。文件类型以图标和名称共同表达，离线和错误状态同时提供文字。iPhone 按 44 × 44 pt 设计触控区域并适配动态字体，VoiceOver 朗读文件名、类型、选中及连接状态。Mac 提供可见键盘焦点与菜单访问。布局方向参考 [Apple 可访问性指南](https://developer.apple.com/design/human-interface-guidelines/accessibility) 和 [Apple 字体指南](https://developer.apple.com/design/human-interface-guidelines/typography)。

### 关键界面状态

| 状态 | 用户看到什么 | 用户可以做什么 |
| --- | --- | --- |
| 首次连接 | 「连接家庭共享」、固定服务器标签、用户名和密码、记住密码选项 | 输入凭据，点击「连接」后按系统提示授予局域网访问。 |
| 载入目录 | 目录标题与轻量加载占位。刷新已有目录时保留当前列表。 | 返回上级或切换共享。离开的目录请求可取消。 |
| 空目录或筛选无结果 | 「此文件夹为空」或「没有匹配的文件」 | 新建文件夹或清除筛选。 |
| 连接中断 | 保留已载入的列表并标记「已断开 · 上次更新于 …」 | 重连或查看已有完整缓存。远程写入入口在重连前禁用。 |
| 预览加载或失败 | 文件名、传输进度或「正在缓冲」。失败时显示权限、格式、空间或连接原因。 | 取消、返回，或在条件恢复后重试。 |

## 4. 连接与目录浏览

1. **固定连接。** App 从 Xcode 构建配置读取唯一域名和端口，例如 `files.example.com:445`。每个预置入口包含显示名、共享名和起始路径。设置页显示固定地址和连接状态，从退出登录入口可返回登录页切换账号。目录操作以预置入口的起始路径为边界，服务器 ACL 负责最终授权。
2. **登录与恢复。** 用户主动点击「连接」后建立 SMB 会话。连接成功且用户选择保存后，支持 Secure Enclave 的 Mac 将登录凭据加密并绑定设备验证。同一台 Mac、同一系统账号可在兼容版本间使用。iOS 及不具备 Secure Enclave 的 Mac 使用系统 Keychain。有已保存的登录时，登录页默认展示「解锁并连接」，下方可切换到账号密码登录。系统设备验证通过后才读取凭据。macOS 支持 Touch ID 或 Mac 登录密码，iOS 支持 Face ID、Touch ID 或设备密码。应用启动时显示登录页。退出登录时删除已保存凭据，关闭会话并清理该账号的本机缓存。涉及局域网连接时提供系统用途说明。macOS 沙盒构建启用出站网络权限。[Apple 局域网隐私说明](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) · [出站网络权限](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.network.client) · [Keychain Services](https://developer.apple.com/documentation/security/keychain-services)
3. **网络路径。** 仅协商 SMB 3.0、3.0.2 或 3.1.1，并要求 SMB 加密。连接使用构建配置指定的 TCP 端口。域名和端口默认留空。接入时确认服务器方言、认证方式、签名和加密要求。首版按家庭局域网或用户现有 VPN 可达设计。若域名在外网解析，验证 VPN 上的 DNS 与路由。域名的公网可解析性和 SMB 可达性分别测量。[Microsoft SMB 网络防护指引](https://learn.microsoft.com/en-us/windows-server/storage/file-server/smb-secure-traffic)
4. **列表更新。** 默认文件夹在前，按名称自然排序。支持按名称、日期、大小排序，筛选只匹配当前目录的文件名。后续打开已浏览目录时可以先显示本会话的目录快照，再核对服务器；切换目录时取消过期请求，避免旧响应覆盖当前目录。快速滚动时先使用类型图标，避免对每行额外发起预览读取。
5. **错误区分。** 至少覆盖域名无法解析、连接超时、系统局域网访问被拒、登录失败、共享不存在、目录无权限及服务端断开。可确定原因时在原位置给出对应动作，如「重新登录」「前往设置」或「重试」。登录失败保留用户名和当前入口，便于修正。

## 5. 文件操作规则

| 操作 | 主流程 | 边界与反馈 |
| --- | --- | --- |
| 新建文件夹 | 目录工具栏或「···」→ 输入名称 → 创建 → 刷新目录并定位新文件夹 | 拦截空名、`/`、`\`、`.` 和 `..` 等明显无效值，其余名称由服务器校验。允许中文。遇到同名保留输入并提示修改。 |
| 移动 | 选中项目 → 「移动到…」→ 在目标选择器浏览同一共享内的允许路径 → 确认 | 仅显示可选目录，防止移动到自身、子目录或原位置。同名项目默认跳过并列入结果。服务端执行移动，禁止覆盖，避免客户端用下载再删除模拟移动。完成后刷新源和目标目录。 |
| 删除 | 选中项目 → 「删除」→ 核对名称或数量 → 确认删除 | 支持文件和空文件夹。非空文件夹首版提示先清理内容。按永久删除呈现确认文案，结果以服务器响应为准。预置入口根目录不可移动或删除。 |

操作进行中防止重复提交。批量操作逐项记录成功、跳过、失败与待确认结果，成功项更新列表，失败项保留可操作状态。遇到断网且服务端结果未知时，先重新读取涉及的目录并提示核对，再由用户决定是否重试。并发同名冲突以服务器返回为准，接入验证需覆盖禁止覆盖的实际语义。

**移动对话框示意**

```text
移动到…                                       取消
已选择 2 项
文档共享 / 归档

▸ 2025
▸ 2026

                                [ 移动到此文件夹 ]
```

## 6. 原生预览

| 文件类型 | 首版使用体验 | 原生能力及边界 |
| --- | --- | --- |
| PDF | 翻页、滚动、缩放 | 将远程文件写入 App 临时目录，再通过 `PDFKit` 的 `PDFView` 查看。读取失败、文件损坏或需密码时显示相应提示。 |
| TXT | 滚动、只读、选择及复制文本 | 使用 `UITextView` / `NSTextView` 只读显示。首版承诺 UTF-8（含 BOM）。编码无法识别时明确提示。 |
| 图片 | 查看、缩放，长宽比保持原样 | 首版验收 JPEG、PNG、HEIC。用 `ImageIO` 按显示尺寸解码，避免大图以全分辨率加载进内存。 |
| 视频 | 原生播放控制、暂停、进度拖动和缓冲反馈 | `AVPlayer` + `AVKit`，首版验收 MP4 容器内的 H.264 / AAC。优先验证用 `AVAssetResourceLoader` 衔接 SMB 范围读取。文件扩展名相同也可能因实际编码不同而无法播放。 |

预览入口依据类型路由，组件之间共享关闭、取消、错误反馈和缓存规则。关闭预览后取消仍在进行的读取。PDF、TXT、图片超过临时文件大小上限时提示限制，其他类型显示基本文件信息和「暂不支持预览」。若视频范围读取达不到首发门槛，降级为先完整下载再播放，仅对大小和可用磁盘空间符合条件的文件开放，并展示文件大小、进度及取消操作。未能流式播放的范围和影响需在首发评审时明确。参考 [PDFView](https://developer.apple.com/documentation/pdfkit/pdfview) · [Image I/O](https://developer.apple.com/documentation/imageio) · [AVAssetResourceLoader](https://developer.apple.com/documentation/avfoundation/avassetresourceloader) · [AVKit](https://developer.apple.com/documentation/avkit)。

## 7. 技术设计与性能

- **客户端结构。** Swift 与 SwiftUI 共用文件项、路径、排序和操作状态。macOS 采用可折叠分栏，iPhone 采用导航栈。各平台分别接入键盘、菜单、手势和原生预览容器。[Apple SwiftUI 分栏导航说明](https://developer.apple.com/documentation/technotes/tn3154-adopting-swiftui-navigation-split-view)
- **SMB 适配层。** 为共享连接、目录读取、元数据、范围读取、新建、移动及删除定义统一接口。客户端使用基于 `libsmb2` 的本地 `AMSMB2` 源码包，双端都只协商 SMB 3。通过实际服务器验证认证方式、范围读取、取消及文件操作。[AMSMB2 源码和许可证](https://github.com/amosavian/AMSMB2)
- **并发与缓存。** 网络、文件 I/O 和解码放在主线程之外。目录请求与大文件读取独立调度，切换目录和预览时可取消消费并抑制过期结果。只缓存已完整写入的预览文件，按账号、主机、共享、路径与可用的修改标记校验。缓存按容量回收，初始评估值为每账号 512 MB。退出登录或清理缓存时移除对应预览与目录快照，日志中省略凭据和完整远程文件路径。

### 性能与发布验收

以下是设计目标。接入真实服务器后，用固定测试文件、设备、网络与构建版本记录结果。每项延迟目标按冷/热条件分别计时至少 30 次，记录 P95。建议基线为 iPhone 13 与 M1 Mac、同一局域网、到服务器 RTT ≤ 10 ms、实测 SMB 顺序读吞吐 ≥ 20 MB/s。

| 验收项 | 目标 |
| --- | --- |
| 界面响应 | 点击进目录或打开预览后，100 ms 内出现选中、过渡或加载反馈。加载中仍可返回。 |
| 目录打开 | 已连接、首次读含 1,000 项的目录，P95 ≤ 2 s 呈现可用列表。已有当前会话快照时，P95 ≤ 300 ms 显示首屏，再后台校验。 |
| 长列表滚动 | 5,000 项目录持续滚动 10 秒，首屏和滚动阶段仅读取目录元数据。以 60 Hz 设备为基线，Instruments 记录的帧间隔 P95 ≤ 33 ms，主线程无超过 100 ms 的文件或网络任务。 |
| 文档和图片 | ≤ 10 MB 的 PDF 与图片、≤ 1 MB 的 UTF-8 TXT，首次从 SMB 打开到可查看 P95 ≤ 3 s。 |
| 视频 | 在同一基线下，以约 1 GB 的 1080p H.264/AAC、MP4 文件测试，码率 8–15 Mbps，首帧 P95 ≤ 4 s，跳至未缓存位置后恢复播放 P95 ≤ 3 s。完整下载降级路径另测进度、取消和磁盘占用。 |
| 文件正确性 | 双端对同一测试共享完成新建、移动、删除。覆盖中文及长文件名、同名、只读、非空目录、项目被另一客户端更改、中途断网及批量部分失败。核对最终服务端状态。 |
| 恢复和可访问性 | 真机验证首次局域网授权、拒绝后恢复、重连和重新登录。验证 VoiceOver、动态字体、深色模式和 Mac 键盘操作。关闭大文件预览后目录恢复原位置。 |

## 8. 研发顺序与待确认项

1. **连接验证。** 用脱敏测试配置，在 Mac 与 iPhone 真机上验证 DNS、登录、预置入口、权限、目录读取和服务端移动规则。并行验证一份代表性大视频的范围读取与拖动进度。在确定 SMB 库前核实许可及分发方式。
2. **文件浏览与操作。** 落地双端目录、状态反馈、排序筛选、目标目录选择、新建和删除。用独立测试目录验证批量操作和断网后核对。
3. **预览与首发评审。** 接入四种预览，回归弱网、大目录、键盘和 VoiceOver，记录性能测量值。根据视频测试结果确定流式或完整下载路径及文件大小上限。

进入开发时需确认固定域名及三个入口的映射、服务器实际连接与认证要求、常见视频编码、最旧需要支持的设备及预期分发方式。本文的系统版本、格式矩阵和性能数值均为首版提案。

<!-- 概念图使用内置 ImageGen。生成及修订提示词如下。
Use case: ui-mockup. Create a wide 3:2 high-fidelity product design presentation image for an original native SwiftUI SMB file manager named ShareShelf. Flat straight-on screen designs without physical device bezels, no slide title, fills the canvas. Two clearly readable screens on a cool near-white background, left a large landscape macOS app window taking 72% of width, right a tall iPhone screen taking 24%. Align them vertically around center. Original clean contemporary enterprise utility style, restrained indigo #364EC8 accent, white canvas, pale gray blue sidebar, slate typography, fine separators and outlined system-style icons, no gradient, native light appearance. Mac window: traffic lights, slim left rail with ‘ShareShelf’ and selected ‘Home Share’, top toolbar with ‘New Folder’ button and unobtrusive icon actions, breadcrumb ‘Home Share / Documents’, title ‘Documents’, compact table with Name, Modified, Size columns. File rows ‘Archive’, ‘Photos’, ‘Guide.pdf’, ‘Notes.txt’, ‘Trip.mp4’ with appropriate small folder/file glyphs, selected Guide.pdf in light indigo. A narrow integrated right preview pane shows a restrained clear PDF document with a simple blue diagram. iPhone: native large title ‘Documents’, back button ‘Home Share’, ellipsis for actions, matching file list and icons, no global tab bar. Edge-to-edge layout, realistically aligned with comfortable white space. Use these short English example strings only for legibility. No external branding, unnecessary captions, shadows limited to subtle window edge. This is a concept mockup, no photorealistic surfaces.

Edit this specific UI concept screenshot and preserve the clean visual design, panel dimensions, Mac and iPhone relative size, blue accent, file list, PDF preview, typography and mobile screen. Make the Mac screen match the actual MVP scope exactly. In the Mac left sidebar, keep ShareShelf, then replace the entire navigation list with exactly four rows, in this order: ‘Home Share’ (selected, server icon), ‘Media’ (server icon), ‘Family’ (server icon), ‘Settings’ (gear icon). Remove ‘Recents’, ‘Favorites’ and ‘Transfers’ completely. In the Mac top toolbar to the right of the New Folder button, replace ALL existing right hand icons with just three clean icon-only actions in order: magnifying glass (filter), circular arrow (refresh), and rectangle with right section (preview). No other right toolbar icons. The phone should be unchanged except Guide.pdf row should have the same white background as the other rows, since users in a file list tap a row to open it. Keep landscape image composition. Do not introduce any other features or text.
-->
