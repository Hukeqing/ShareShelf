# ShareShelf 发布指南

[English](../../RELEASING.md)

## 发布源码

从已审查的源码树创建首次公开提交。如果导入已有仓库，推送前扫描计划公开的提交、标签和分支，检查是否包含私有服务器地址和凭据。另行核对 Git 跟踪清单。排除本机 Xcode 状态、签名配置、私有配置、崩溃报告、编译产物和内部设计文档。保留共享的 Xcode 方案与 `Package.resolved`。

发布时包含根目录许可证和[第三方声明](THIRD_PARTY_NOTICES.md)。用 Xcode 构建 macOS 和 iOS，检查应用是否包含 `PrivacyInfo.xcprivacy`。用测试账号验证 SMB 共享发现、手动填写共享以及已保存登录的删除流程。

隐私清单涵盖偏好设置、文件时间戳和磁盘空间查询。应用连接用户配置的 SMB 服务器，服务器配置和收藏保存在本机，已保存的密码使用系统保护机制。提交商店前，结合实际分发的构建和依赖核对隐私披露及 API 使用理由。

## 应用安装包

Actions 使用与本机 Apple Silicon 构建相同的 Xcode 设置生成 DMG。DMG 没有 Developer ID 签名或公证票据，从 GitHub 下载后，macOS 可能要求在「隐私与安全性」中手动确认。GitHub 会按发布标签自动生成仓库源码压缩包。

分发二进制前，提供实际链接的原生库对应的源码、适用的许可证声明和构建或重新链接材料。根据[第三方声明](THIRD_PARTY_NOTICES.md)中锁定的清单和脚本核对版本、构建参数及补丁。macOS 版本静态链接 libmpv，需要验证使用对应版本重新链接的材料。

## GitHub Actions 发布 DMG

[发布工作流](../../.github/workflows/release-macos.yml)沿用 Kieps 的发布指令。在合并到 `main` 的合并提交或 squash 提交消息里单独写一行 `/release v0.1.0`。每次提交只使用一条指令，版本号由三段数字组成。没有发布指令的合并会跳过打包。建议通过分支保护要求发布提交经过审查。

arm64 构建和 DMG 校验均通过后，流程会在该提交上创建标签，将 DMG 上传至 Release 草稿，再发布。发布作业使用自带的 `GITHUB_TOKEN` 和 `contents: write` 权限。

若发布中断，可重跑同一次 Actions 运行来继续处理草稿。已发布的版本会保留原附件。如果标签指向其他提交，发布会停止。仓库启用了标签规则时，请允许工作流创建对应的发布标签。
