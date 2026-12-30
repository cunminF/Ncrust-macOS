# AGENTS.md — Ncrust for macOS（独立仓库）

本仓库是 Ncrust 的 **macOS 原生客户端独立仓库**（Swift 6 工具链、`swiftLanguageModes: [.v5]`、SwiftUI + AVPlayer，最低 macOS 14.0），源自本地定制分支 `custom/macos-port` 的 `macos/` 部分。

## 仓库边界（重要）

- **只包含 macOS 工程与代码**：`Package.swift` 在仓库根目录，源码在 `Sources/`，测试在 `Tests/`，资源在 `Resources/` 与 `Sources/NcrustApp/Resources/`，打包脚本在 `scripts/`。**不要向本仓库加入 Android（`:app`、Gradle、`*.kt`）或其他平台代码。**
- **不把 `spec/` 提交进仓库**：根目录 `spec/` 只是 `scripts/sync_spec.sh` 从上游原仓库 `https://github.com/GuitaristRin/Ncrust`（固定标签 `CrateStack-20261210A`）拉取的**本地测试夹具缓存**，已被 `.gitignore` 的 `/spec/` 规则忽略。修改协议或业务规则时，先在本地 `spec/` 同步上游夹具并核对，不要往版本库里塞 `spec/` 文件。
- **不含应用内自更新**：`SettingsView` 明确注明；不要消费或恢复 `spec/fixtures/update` 用例。
- 绝不把 Cookie（`cookie.txt`）、`keystore.properties`、`password.txt`、私钥或签名证书私钥提交进仓库或打印到日志。测试用 Cookie 放 `~/.ncrust-macos-dev/cookie.txt`（`0600`，目录 `0700`）。

## 构建与测试命令（在仓库根目录执行）

```bash
./scripts/sync_spec.sh              # 首次或外层没有 spec/fixtures 时，从原仓库拉取共享测试夹具到本地（gitignored）
swift build                         # 编译
swift test                          # 默认离线测试：183 个方法，172 通过 / 11 环境门控跳过 / 0 失败
scripts/make_app.sh release         # 构建并签名 dist/Ncrust.app（dist/ 已 gitignore）

# 在线只读集成测试（需要 ~/.ncrust-macos-dev/cookie.txt）
NCRUST_LIVE_TEST=1 NCRUST_AM_LIVE=1 swift test --filter "Live"
```

写探针（`NCRUST_PL_NETZERO_PROBE=1` 净零歌单写、`NCRUST_LIKE_ROUNDTRIP=1` 红心往返还原）只在单独显式设置时运行，普通 `swift test` 与 `NCRUST_LIVE_TEST=1` 都不会触发；非零增删/删单/重排永不自动对真实账号执行。

## 模块

| Target | 职责 |
|---|---|
| `NcrustCrypto` | eapi / weapi / xeapi 加密与签名 |
| `NcrustCore` | 领域模型、7 级音质阶梯、队列状态机、`LrcParser` 合并、权益/试听判定 |
| `NcrustNetwork` | `NcmTransport`、`CookieSession`（`cookie.txt` 0600、`loginEpoch`、持久 `deviceId`）、`NcmAPIClient`/`NcmMusicCatalogAPI`、`WatchmanTokenProvider`（WKWebView 易盾 Watchman `getToken`）、`XeapiStateManager` |
| `NcrustOffline` | `DownloadManager`（Range 续传、`fLaC`/MP3 头与 AVAsset 时长校验、拒绝 NCM `CTEN`、本地优先） |
| `NcrustAudioMatch` | 麦克风（CoreAudio HAL 预检防零输入崩溃）+ ScreenCaptureKit 系统内录、8kHz 重采样、离线 WKWebView WASM 指纹 |
| `NcrustPlaylist` | eapi 身份 Cookie + CSRF 歌单写入、全局 2s 串行写闸、写前备份 fsync、写后读回、0600 pending 只读恢复 |
| `NcrustApp` | SwiftUI 界面、`AppModel`（红心串行同步队列）、`PlayerEngine`、原窗口内共享封面展开 `FullPlayerView`、`NowPlayingController` |

## 关键协议与安全不变量

- **红心写入**只走 xeapi `/api/v1/radio/like`，token 必须来自 `WatchmanTokenProvider` 的 `getToken` 真 token（拒绝空或 `<64` 位，`ac.dun.163yun.com/v3/b` 的 32 位初始化串会触发 `524`）；同一 token 同时进加密体 `checkToken` 与 `X-antiCheatToken` 头。只有**读回红心歌单命中期望状态**才清 pending；200/502 只代表受理（可做只读延迟复核，绝不重写）；永不回退旧 eapi/weapi `radio/like`。所有红心入口不得改动 `player.queue`。
- **歌单写**：`op` 白名单仅 `"add"`/`"del"`/`"update"`，`trackIds` 不带引号；删除与排序先备份后写；`manipulate/tracks` 重排须完整快照逐位读回确认；批量删除逐个走 `playlist/delete`，不用 `playlist/remove`。
- **签名与 TCC**：`scripts/make_app.sh` 优先用本机固定代码签名证书 `Ncrust Local Code Signing` 并执行 `codesign --verify --strict`，保证重编后「屏幕与系统录音」「麦克风」权限记忆不丢；没有该证书才退回 ad-hoc 并打印警告。授权内录后必须重启 App。

## 许可与提交规范

- 许可证 **MITNC-1.0**（`MIT + NO CLAUDE`，`LicenseRef-MITNC-1.0`），`LICENSE` 正文保持与官方 `v1.0` 冻结文本一致（仅版权行 `Copyright (c) 2026 cunminF`），不随意改动。根目录 `NOTICE` 中的上游 Ncrust MIT 全文与 `Sources/NcrustApp/Resources/audio_match/` 内的第三方 MIT `LICENSE.txt`/`NOTICE.txt` **必须保留**。
- Commit 使用 Conventional Commits + 中文 subject（如 `feat: …` / `fix: …` / `docs: …`），不创建平行 `*_log.md`。
