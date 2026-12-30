# Ncrust for macOS（原生 SwiftUI 移植）

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-red.svg)](https://github.com/the-shop/mitnc/blob/v1.0/LICENSE)

Ncrust 的 **macOS 原生客户端**，将本地 Termux 定制版（基于 [GuitaristRin/Ncrust](https://github.com/GuitaristRin/Ncrust) 标签 `CrateStack-20261210A` + 听歌识曲与离线下载定制）移植到 **SwiftUI + AVPlayer**。

- **本仓库只包含 macOS 工程与源码**：`Package.swift` 就在仓库根目录，`git clone` 后直接进入本目录即可 `swift build`；**不包含 Android 或其他平台代码**，不使用 Gradle。
- **共享测试夹具链接原仓库**：测试用到的 `spec/fixtures`（110 条用例）由 `scripts/sync_spec.sh` 从原仓库 [GuitaristRin/Ncrust](https://github.com/GuitaristRin/Ncrust)（固定标签 `CrateStack-20261210A`）拉取到本地 `spec/fixtures`，该目录已被 `.gitignore` 忽略，**不会上传到本仓库**。
- **许可证**：本项目自身代码与文档采用 **[MITNC-1.0](https://github.com/the-shop/mitnc/tree/v1.0)**（`MIT + NO CLAUDE`，SPDX：`LicenseRef-MITNC-1.0`），全文见 `LICENSE`，上游与第三方 MIT 声明保留在 `NOTICE`（详见文末[「开源许可与第三方声明」](#开源许可与第三方声明)）。
- 版本：`0.1.0`（`CFBundleVersion = 1`），独立版本线，默认分支 `main`。
- Bundle ID：`com.takahashirinta.ncrust.macos`，最低系统 **macOS 14.0**，Apple Silicon / Intel 随 Swift 工具链默认架构构建。
- **不包含应用内自更新**（`SettingsView` 明确注明）。因此上游 `spec/fixtures/update` 在本客户端不适用、未被测试消费。
- **非官方第三方客户端**：与网易云音乐官方无隶属、授权或背书关系，仅供学习交流使用；接口与风控策略变动可能影响可用性，请自行承担账号使用风险。

## 功能概览

### 基础音乐客户端（对齐安卓主干 + 本地定制基线）

- **登录**：PC 客户端指纹 `type=3` 扫码登录（`interfacepc.music.163.com`，二维码内容 `https://music.163.com/login?codekey=<unikey>`，2s 轮询）+ **手动粘贴 Cookie 登录**（桌面端补充通道，粘贴后用 `/eapi/w/nuser/account/get` 校验并持久化）。Cookie 以 `0600` 写入 `~/Library/Application Support/Ncrust/cookie.txt`（目录 `0700`）。响应侧 `Set-Cookie` 轮换只合并变化键并落盘，不改变 `loginEpoch`；只有显式登录 / 退出才递增 `loginEpoch`。
- **首页发现**：登录后显示每日推荐、私人 FM、推荐歌单（eapi `/eapi/v1/discovery/recommend/resource`，实测匿名返回 `code:301`，登录后返回 10 个）、新歌速递、新碟上架。首页加载带代次保护，匿名慢响应不会覆盖已登录结果。
- **搜索**：500ms 防抖，四个分类 Tab：单曲（`type=1`）、专辑（`type=10`）、歌手（`type=100`）、歌单（`type=1000`），保留搜索历史；歌单卡片带右键操作菜单。
- **详情页**：歌单详情（完整 `trackIds` 核对后分批取详情）、专辑详情、艺人详情（`/api/artist/albums/{id}` 取艺人信息与专辑 + `cloudsearch type=1` 按艺人精确过滤热门歌；REST `/api/artist/detail/{id}` 实测 404 不用）。歌单/专辑/艺人头部为紧凑布局（112pt 封面，「播放全部 / 加入队列 / 刷新」三按钮位于「歌单主 · 曲目数」下一行），曲目表格占主要空间。
- **我的音乐库**：我的歌单（含「我喜欢的音乐」红心歌单）、收藏专辑；本地缓存喜欢的歌曲 ID。
- **播放内核**：`AVPlayer` + `AVQueuePlayer` 语义自研队列控制，7 级音质阶梯按 `spec/fixtures/quality` 降级（Mac 原生支持 FLAC 解码，`supportsFlac: true`），拒绝外链 `outer/url` 兜底，非会员遇 VIP 可按设置跳过或试听（试听片段不计听歌上报）；5 种播放模式（列表循环 / 单曲循环 / 随机 / 顺序 / INFINITY 相似歌与私人 FM 续播）；`PlaybackStateManager` 对应会话持久化与恢复。
- **歌词与单曲播放页**：歌词缓存命中即显示且**不再发网络请求**（对齐安卓 `PlayerViewModel.fetchLyrics`），`tlyric` 双语按 `LrcParser.merge` 合并、支持歌词偏移。点击迷你播放栏封面/歌名或按 `⌘L` **在原窗口内展开 FullPlayerView**（不弹新窗口或 sheet）：迷你条槽位与大封面槽位之间只有**一张共享封面**连续变形，不透明面板纯位移滑入，展开期间底层控件不进入辅助功能树、Esc / `⌘L` / 「收起」收回。
- **系统媒体控制与上报**：`MPNowPlayingInfoCenter`（标题/歌手/专辑/时长/进度/封面）+ `MPRemoteCommandCenter`（播放/暂停/切换/上一首/下一首/拖动进度/喜欢 `likeCommand`）；播放上报走 eapi `clientlog.music.163.com/eapi/feedback/weblog`（`os=osx` 身份，`startplay` + 自然结束或 ≥80% 时 `play`，试听不发）。

### 定制功能 1：离线下载（`NcrustOffline` + `DownloadsView`）

- **入口**：左侧边栏「离线/下载」（识曲与下载分组）、右键/多选菜单「下载」、播放栏下载入口；下载管理页支持查看进度、暂停/续传、取消、删除与「播放本地歌曲」。
- **下载资格**：只接受完整非试听曲目（`classifyPlayback` 规则排除 `freeTrialInfo` 等试听/权益受限项），VIP 权限按当前登录态与权益判定。
- **落盘校验（三重）**：
  1. 拒绝 NCM 加密容器头 `CTEN`；
  2. 文件头必须是 FLAC `fLaC` 或 MP3（`ID3` 或 `0xFF` 同步头）；
  3. 用 `AVAsset` 读取实际时长校验完整性：实测时长 `< 10s` 判失败，或对期望时长 `>= 60s` 的曲目实测 `< 0.7 × expected` 判失败（防止把截断/试听片段当完整曲）。
- **传输**：Range 断点续传（`206` 追加、`200` 重写），暂存文件为 `~/Library/Caches/Ncrust/dl_staging/<songId>_<ext>.part`，全部校验通过后才移动到音乐目录并清理 `.part`；失败/取消清理残留分片。下载时尽力拉取封面小图保存到本地封面目录，供 Now Playing 与本地列表离线显示。
- **存储位置**：默认 `~/Music/Ncrust`（文件名如 `林俊杰 - 江南.flac`），可在下载设置中改选目录。下载元数据 JSON 键名与安卓 `OfflineDownloads` 对齐（`song`/`uri`/`fileName`/`ext`/`level`/`br`/`size`/`tree`/`coverLocal`/`at` 等），`song` 内嵌键为 `id`/`name`/`artist`/`album`/`cover`/`dur`/`fee`/`st`。
- **本地优先播放**：`NcmAPIClient.localPlaybackProvider` 在每次取链前优先返回可读本地文件 URI（带 `isLocal = true`，播放栏显示 `本地·FLAC` 等徽标）。可读性检查带 **20s 缓存 TTL**，本地文件播放出错进入 **60s 冷却**并回退在线流（只重试一次防循环）；文件被外部删除后自动失效回在线。**完全断网时播放已下载且歌词已缓存的歌曲不会发出任何网络请求**（由 `testOfflinePlaybackWithNetworkCompletelyDownMakesZeroRequests` 锁定）。

### 定制功能 2：听歌识曲（`NcrustAudioMatch` + `AudioMatchView`）

- **双音源**：
  - **系统内录**：`ScreenCaptureKit`（`SCStream` 音频流，排除/包含本进程音频按实现配置）捕获系统播放声音。需要 macOS「屏幕与系统录音」（录屏）权限，且**授权后需重启 App 生效**。本进程内播放时不会打断本机播放（已实测边播《江南》边内录识别成功）。
  - **麦克风**：`AVAudioEngine.inputNode` 采集环境外放声音，需 USB/外接麦克风等输入硬件与麦克风权限。**先用 CoreAudio HAL 预检输入设备数与默认输入 ID，再触碰 `inputNode.inputFormat(forBus:)`**——零输入硬件的 Mac（如 Mac Studio 未插麦）上直接访问 `inputFormat` 会让 AVFAudio 段错误崩溃，预检后安全抛 `AudioCaptureError.noInputDevice` 并在界面显示橙色无麦提示。
- **采样与指纹**：统一重采样为 **8 kHz 单声道 Float32**；采集 **3 秒或 6 秒**两档（对应 24,000 / 48,000 样本），实时显示输入电平，过静（RMS `< 0.0008`）给出提示。指纹使用安卓原封不动带来的 WASM 模块（`Sources/NcrustApp/Resources/audio_match/`，`afp.js` / `afp.wasm.js` / `index.html`，MIT 许可保留在 `LICENSE.txt`），在本地离线 **WKWebView** 中运行，不上传原始录音。
- **识别接口与补全**：`GET https://interface.music.163.com/api/music/audio/match`（查询参数 `sessionId=0123456789abcdef&algorithmCode=shazam_v2&duration=<3|6>&rawdata=<指纹字符串>` 按 Java `URLEncoder` 规则编码，防止 `+` 被解析成空格、`times=1&decrypt=1`；`GenerateFP` 返回的 `rawdata` 指纹字符串本身是 Base64，与安卓实现对齐）。返回候选后批量调 `/eapi/v3/song/detail` 补全封面与时长，并按 `startTime` 展示匹配位置。
- **从匹配位置播放**：结果卡片支持一键播放与「从匹配位置播放」（`PlayerEngine.playFromOffset(song:startTimeMs:)` 跳到 `startTimeMs` 起播）。
- **跨宿主指纹一致性**：`WasmFingerprinterTests` 直接用本机 Node `require('afp.js')` 跑 `GenerateFP` 与 App 的 WKWebView 指纹输出对比，结果逐字节相等（`NODE_XCHECK_A_EQUAL=true len=192`、`NODE_XCHECK_B_EQUAL=true len=620`），并用 golden 值锁死。

### 红心功能（点红心 / 取消红心，编辑「我喜欢的音乐」）

- **点击入口**（全部只调 `AppModel.setLike` / `toggleLike`，**不会触发整行播放或改变播放队列**）：
  - 歌曲表格最右侧「红心」列：粉色实心 `heart.fill` 表示已红心，空心 `heart` 表示未红心（按钮 `.borderless`，不冒泡到行点击）。原歌名旁的静态小图标已移除，统一收敛到这一列。
  - 右键菜单：单曲「设为红心（喜欢）/ 取消红心」；多选「将所选设为红心（喜欢）/ 取消所选红心」（只处理尚未处于目标状态的曲目）。
  - 底部播放栏左侧歌名旁的心形按钮：切换当前播放歌曲红心。
  - 单曲播放页（原窗口内展开的 `FullPlayerView`）内的心形按钮。
  - 菜单栏「播放 → 切换当前歌曲红心」快捷键 **`⌘⇧L`**，以及系统媒体控制 `MPRemoteCommandCenter.likeCommand`（同样切当前歌曲红心）。
  - 未登录时点击会提示「请先登录后再设置红心」并弹出登录界面，不发请求。
- **红心歌单（「我喜欢的音乐」）联动**：
  - 红心歌单判定优先 `specialType == 5`（`isLikedPlaylist(detailId:specialType:)` 同时认 `canonicalLikedPlaylistId`）；`getLikedPlaylistId(uid:)` 定位顺序为 `specialType == 5` → 名称精确等于 `我喜欢的音乐` → 名称包含 `喜欢的音乐` → 其他 `specialType != 0`（用户红心歌单名称可能显示为 `<昵称>喜欢的音乐` 的自定义名称）。
  - 在红心歌单页内点某行行尾「取消红心」（或右键/多选「取消红心」）即走 `like=false` 从红心歌单移除；红心歌单**不提供**普通歌单的 `op=del`「从本歌单移除」入口。待取消（`pendingLikes[id] == false`）的行先压暗至 40% 不透明度，头部显示「点行尾红心取消喜欢」与待同步计数/「重试」按钮；当 `likeSyncBusy` 从 `true` 变回 `false`（本轮同步结束）后自动 `load(force: true)` 重读详情，已确认的取消项从列表消失、计数更新。
- **易盾反作弊 token（`WatchmanTokenProvider`）**：xeapi 收藏只走 `/api/v1/radio/like`（`INTERFACE_URL`），**严禁回退老 eapi/weapi `radio/like`**。
  - token 由 `NcrustNetwork/WatchmanTokenProvider.swift` 提供：在本进程一个复用的隐藏 `WKWebView`（非持久 `websiteDataStore`，`baseURL` 为 `https://music.163.com/`）中加载易盾官方脚本 `https://acstatic-dun.126.net/tool.min.js`（脚本本身需联网拉取，token 在本进程 WebKit 内计算），参数 `productNumber = YD00000558929251`、`businessId = bd5d2f973ef74cd2a61325a412ae54d9`（对齐上游 `api-enhanced` `register_checktoken_v2.js`）。
  - `initWatchman({ auto: true, ... })` 的 `onload` 后直接 `inst.getToken(businessId, cb)`（**不先调 `I()`**，实测先调会导致不回调），结果经 `window.webkit.messageHandlers.ncrustWatchmanBridge.postMessage` 按请求 UUID 回传。实例复用、**每次写入现取 token 不缓存**；单次取 token 15s 超时只作用于读取 token，绝不重放业务写。
  - 客户端强制校验 token **非空且长度 ≥ 64**（真 token 约 170 位、`9ca17ae2e6ff` 开头；这会直接拒掉旧 `ac.dun.163yun.com/v3/b` 返回的 32 位初始化串——实测拿它写必回 `524` 且不入红心）。取不到合格 token 时抛 `.antiCheatUnavailable`，`submitted = false`，**本次写入不提交**，保留 pending。
  - 同一 token 同时放进加密业务体 `checkToken` 与 `X-antiCheatToken` 请求头。xeapi 公钥响应 `data.timestamp` 线上为 JSON 数值，`XeapiStateManager.timestampText` 已处理数值转十进制字符串（排除布尔）后再算 HMAC 验签。
- **同步确认与安全规则**：
  - `LikeWriteOutcome.isConfirmedSuccess` 严格等于 **`confirmedByReadBack == true`**；业务码 `200` / `502` 只代表服务端受理（`502` = 已在期望状态），`505` 等其他码不算受理，`524` 单独给出风控文案。**只有当前意图自己的读回（拉红心歌单完整 ID 集合核对）命中期望状态才清除 pending**；若 `200/502` 已受理但首次读回未同步，延迟 1.5s 做一次**只读**复核（绝不重写），仍不符则保留 pending。
  - **先落盘再发送、串行处理**：每次 `setLike` 先乐观更新 `likedIds` 并把意图写入 `~/Library/Application Support/Ncrust/pending_likes.json`（`0600` 信封 `PendingLikesEnvelope(ownerUid: Int64?, items: [Int64: Bool])`，JSON 含 `ownerUid` 与 `items` 两键，`items` 为 Swift `[Int64: Bool]` 默认 Codable 扁平数组形态如 `[123, true]`、空表为 `[]`；兼容读取旧版裸 `[Int64: Bool]` 文件，读入后 `ownerUid` 视为 `nil`），再由单个串行 worker 消费。同一首新歌连续点红心/取消以最后一次意图为准，旧响应不得清除新意图（比较 `pendingLikes[songId] == desired` 且检查 `loginEpoch`）。
  - **防自动重放**：实例级 `autoAttemptedLikeKeys`（键 `uid|songId|desired01`）保证同一意图在自动流程中**至多提交一次写请求**；多个 `setLike` 连点合并进同一个运行中的 worker（force 请求通过 `likeManualForceRequested` 合作标志由运行中的循环吸收，不另起并发循环），循环有界。只有用户手动点「重试」（`retryPendingLikes()` → `processPendingLikes(force: true)`）或 `reloadLibraryFromCloud` 才解锁当前 pending 意图各重试一次；普通刷新只读合并，绝不借刷新偷偷重写。永不自动回退或重放结果未知的写请求。
  - **跨账号隔离**：pending 文件带 `ownerUid`，与当前 `sessionState.userId` 不一致时清空异账号遗留 pending（不写入新账号）；登出清空 owner 与 pending；`Set-Cookie` 轮换不改变 `loginEpoch`，不会误判为切号。
  - **手动重试与状态展示**：红心歌单头部「重试」按钮（`重试待同步红心`）与「设置（⌘,）→ 红心同步」区块（显示待同步条数、`lastLikeSyncIssue` 最近一次未确认原因、「重试全部待同步红心」按钮）。
  - **播放队列不变**：点红心/取消红心全程不修改 `player.queue` 或当前播放曲目。
- **歌单管理写操作**（建/删/改名/增删曲目/排序/收藏他人歌单）见下方独立章节「歌单管理」：已按上游同一套备份与读回确认闭环实现，经实验开关启用。

### 歌单管理（`NcrustPlaylist` + 独立工具窗口）

按上游 `PlaylistRepository` / `PlaylistManager` / `PlaylistEditApi` 逐条对齐移植，**沿用上游实验开关规则**：

- **实验开关**：`AppSettings.playlistManagementEnabled`（对应上游 `playlist_management_enabled`），**新装/旧配置缺省为 `false`**，开关在「设置（⌘,）→ 歌单管理（实验）」。**本机（你的 Mac）已在 Kimi CU 验收时通过设置界面打开并持久化为 `true`**，重启后仍生效，可直接使用；关掉后所有管理入口立即隐藏并关闭已打开的面板。
- **独立工具窗口**：新建表单、编辑信息、添加选择器和写入结果核对共用一个 SwiftUI `Window` 单实例窗口（`id = "playlist-manager"`），**不弹阻塞主窗口的模态 sheet**，你可以一边保留窗口一边操作主窗口播放/浏览。点窗口关闭按钮只隐藏面板，**不会取消已经提交或正在后台执行的写入任务**。
- **可用操作与入口**：
  - **新建歌单**：音乐库「新建歌单」按钮、选择器内「新建歌单并添加」、播放队列侧栏「将队列另存为歌单」、歌曲右键选择器新建。默认**私密（`privacy=10`）**，名称 1–40 字（UTF-16 长度、非全空白），简介 ≤1000 字，`type=NORMAL, subType=NORMAL`。创建成功后依次补齐简介/可见性等差异字段、按批添加曲目；加歌或字段失败不会自动删除已建的新歌单，也不重放创建。
  - **编辑信息**：本人普通歌单详情页平铺「编辑信息」按钮、`管理 ▾` 菜单或库页/卡片右键「编辑信息…」打开，写前从服务端重新拉快照预填名称/简介/隐私；只提交发生变化的字段，逐项串行提交，读回核对全部目标字段；字段间非原子（某字段 405/失败即停止后续字段提交并保留已读回结果）。
  - **添加歌曲**：任意歌曲右键或多选右键「添加到歌单…」→ 只列本人普通歌单的选择器（也可新建后加入）；或本人歌单「编辑曲目 → 选择曲目」勾选后「加入其他歌单…」。已在目标歌单中的 ID 不重复提交；`502`（歌曲重复）只在 `add` 语义下进入逐 ID 读回判定，绝不把整批 502 当全批成功。
  - **移除歌曲**：本人普通歌单歌曲右键「从本歌单移除…」，或「编辑曲目 → 选择曲目」勾选后「移除出歌单…」（支持 macOS 原生 ⌘/Shift 多选）。页内一次确认 → 后台写入 → 读回完整 ID 快照确认目标 ID 已不存在。
  - **调整顺序（云端整表重排，实验性）**：本人普通歌单「编辑曲目 → 调整顺序」，拖动行（List `.onMove`）或点行尾上下箭头/右键菜单调整。仅当 **ID 快照完整且曲目元数据完整加载** 时开放；顺序一旦变脏会锁定分段切换与移除/跨单加入操作，只允许「保存顺序」或「放弃更改」。保存前一次确认 → **写前落盘备份** → `manipulate/tracks` `op="update"` 整表提交（不带引号 Long 数组 `trackIds=[3,1,2]`、`imme="false"`、`ex="false"`，不分批）→ 无论返回 200/514/518 还是其他码，一律重新读取快照并**逐位比对完整顺序**，完全一致才算已确认。
  - **单个删除与批量删除歌单**：详情「管理 ▾ → 删除歌单…」、库页/卡片右键「删除歌单…」、库页「多选 → 删除所选」。**只删除 `creator == 我 && !subscribed && specialType == 0` 的普通歌单**（红心歌单、年度歌单等特殊歌单与收藏的他人歌单在多选中压暗禁用不可选）。删除/排序备份写入 `~/Library/Application Support/Ncrust/playlist-backups/<pid>-<时间戳>-<随机>.json`（`0600`，fsync + 重读比对 JSON 一致后才放行写请求；**备份失败绝不发删除/排序请求**）。批量删除在 UI 上是**逐个循环走完整的「备份 → `playlist/delete`（参数 `pid`）→ 重新读取完整本人歌单列表确认缺席」**，绝不调用 `playlist/remove`（对非本人会回 200 却不生效），不并发、不自动重试失败项；全确认成功只给轻提示，有未完成项保留顶部汇总条（含第一个失败原因）。详情 `404` 本身不算删除成功。
  - **收藏 / 取消收藏他人歌单**：他人普通歌单详情头部「收藏歌单 / 已收藏」按钮、首页/搜索/库卡片右键菜单。走 eapi `playlist/subscribe` / `playlist/unsubscribe`（参数 `id`）；写前读完整本人歌单列表（本人或作者未知、列表不完整、已处目标状态均不提交写），写后只认列表读回（出现在列表即已收藏正面证据；未出现且列表完整才算已取消；读不全为待确认）。`library` 内存缓存用于即时更新按钮与三态 `subscriptionOf`（`true` / `false` / `nil` 未知）。
- **写协议与闭环硬规则**：
  - 全部打 `https://interface.music.163.com` 的 eapi（`/eapi/playlist/...`，加密签名路径 `/api/playlist/...`），请求带 **ClientIdentity 身份 Cookie**（`os=pc`、`appver=3.0.6`、`osver=10.0.19045`，用户已有 `deviceId` 则保留，否则补持久设备 ID；覆盖 `os/appver/osver` 保留原位置）与 body 内 `csrf_token`（取 `__csrf`，附在加密体内）。
  - **`PlaylistWriteGate` 全局严格串行 + 最小 2s 间隔**（从上次写完成时刻计时；Task 链串接避免 actor 重入并发穿闸）。排队等待结束后再次检查 `loginEpoch`，切号后直接中止**不发网络请求**。遇 `405` 限流**不自动重试、不换身份绕限流**。
  - HTTP 状态码与业务码分离判断：HTTP 非 2xx 即使 body 写 `code:200` 也判失败；空响应/非 JSON 判失败；`200 → success`、`502 → duplicate`、`405 → rateLimited`、`403 → illegalRequest`、其他码保留业务码映射问题（301 登录失效触发会话复核，401/403 权限，其他拒绝）。
  - **`op` 白名单**：`op` 只允许代码内写死的 `"add"` / `"del"` / `"update"` 三个字面量（外部 `command` 只传枚举动作，绝不透传字符串 `op`）；`trackIds` 为无引号数字数组字符串 `[1,2]`，不带 `userId` 字段。`add`/`del` 单批最多 500 首，先过滤已处目标状态的增量再分批提交。
  - **完整 ID 快照判定**：`trackIds` 为数组、全部正整数、无重复，且 `trackCount` 存在非负且等于数组长度。解析 `NSNumber` 时用 `CFGetTypeID` 严格区分布尔 `true/false` 与数值 `0/1`（防 Darwin `is Bool` 把 `trackCount:0`、`specialType:0` 误判为布尔）。快照不完整时拒绝增删/重排/删除，并禁止据此确认移除成功。
  - **pending 先落盘再发送**：每次写入前先写 `~/Library/Application Support/Ncrust/playlist_pending/playlist_pending_<uid>.json`（显式键 `action,id,songs,name,description,privacy`，与安卓 JSON 键一致，`0600`、fsync + 重读比对；**不写 Cookie**）。pending 写盘失败则**不发出任何云端写请求**。进程重启后再次打开面板先读 pending 恢复「待确认」状态，「重新读取确认」（`retryRead`）只调用 `repository.verify` **绝不重放任何写请求**；「完成并清除本地记录」（`finish`）只清本机 pending 文件，不撤销云端已发生变更。
  - **账号隔离用 `loginEpoch` 而非整串 Cookie 比较**（遵循 `Set-Cookie` 轮换不 bump epoch 的规则，避免把正常凭证续期当成切号；只有显式登录/退出才 bump epoch）。`PlaylistManagerModel` 用代次令牌 + `GenerationBox` 即时作废在途任务，写前/写后都过账号代数检查。
  - **播放队列不变**：云端歌单新增、移除、重排或删除全程不调用 `player.replaceQueueAndPlay`、不改写正在播放的本地队列快照；只失效对应歌单的内存详情缓存并在确认后重读详情/列表刷新 UI。
- **轻提示与核对反馈三层**：已确认 → 面板自动收起，主窗口右上角弹轻提示横幅（带「打开歌单/查看歌单」跳转按钮与关闭，6 秒自动收起），并刷新歌单库与详情缓存；待确认 / 部分完成 / 失败 → 工具窗口显示「歌单写入核对」视图（结果徽标、问题原因说明、已确认/未确认数量、已确认字段、备份文件路径与「在 Finder 中显示」、只读「重新读取确认」按钮）。

## 目录与模块结构

SwiftPM 包名 `NcrustMacOS`（`swift-tools-version:6.0`，`swiftLanguageModes: [.v5]`），平台 `.macOS(.v14)`。

| Target | 类型 | 职责 |
|---|---|---|
| `NcrustCrypto` | 库 | eapi（AES-128-ECB + MD5 sign）、weapi（双 AES-CBC + 无填充 RSA）、xeapi（公钥/会话与 `C/S/R` 加密） |
| `NcrustCore` | 库 | 领域模型（`Song`/`AlbumItem`/`ArtistItem`/`Privilege` 等）、`QualityLadder` 7 级阶梯、`PlaybackQueueLogic` 队列状态机、`LrcParser` 与 `LrcLine` 合并、`PlayClassifier` 权益/试听判定 |
| `NcrustNetwork` | 库 | `NcmTransport`（Cookie 合并、`Set-Cookie` 处理、HTTP 会话）、`CookieSession`（`cookie.txt` 0600、`loginEpoch`、持久 `deviceId`）、`NcmAPIClient` / `NcmMusicCatalogAPI`（REST / eapi / weapi / xeapi / 扫码登录 / 取链 / `os=osx` 上报 / xeapi 收藏与读回）、`WatchmanTokenProvider`（WKWebView 内易盾 Watchman `getToken`）、`XeapiStateManager`（公钥验签/缓存，`timestamp` 数值兼容）、`AppPaths` |
| `NcrustOffline` | 库 | `DownloadManager`（队列、Range 续传、三重校验、封面落盘、20s 可读缓存与 60s 冷却）、`DownloadUrlResolver`、`DownloadStorage`、与安卓兼容的 `DownloadModels` |
| `NcrustAudioMatch` | 库 | `AudioSampleCapture`（麦克风 + HAL 预检、ScreenCaptureKit 系统内录、重采样到 8kHz）、`WasmFingerprinter`（WKWebView 离线跑 `afp.js`）、`AudioMatchRepository` 与 `AudioMatchProtocol` |
| `NcrustPlaylist` | 库 | `PlaylistProtocol`（payload 白名单与响应解析）、`PlaylistWriteGate`（2s 串行写闸）、`NetworkPlaylistGateway`（身份 Cookie + CSRF + 分页完整性）、`PlaylistRepository`（写前读/备份/写后读回/只读 verify）、`PlaylistFileStore`（0600 pending 与备份落盘校验）、`PlaylistManagerModel`（面板/后台任务、批量删除、收藏同步、代次隔离） |
| `NcrustApp` | 可执行 | SwiftUI App、各页面 View 与歌单管理视图（`PlaylistPanelWindowView`、`PlaylistPanelSheetView`、`PlaylistContextMenuContent`）、`PlayerEngine`、`NowPlayingController`、`AppModel`、`AppPersistence`（设置/歌词缓存 200 条/会话/喜欢 ID/pending 收藏意图持久化）、内嵌 `audio_match` 资源 bundle |
| 7 个 `*Tests` | 测试 | XCTest 离线单测 + 环境变量门控的 live / 探针测试（含 `NcrustPlaylistTests`）；测试自动上溯定位本地 `spec/fixtures/`（monorepo 内自动用外层目录，独立仓库用 `scripts/sync_spec.sh` 拉取的本地缓存），**夹具本身不提交进本仓库** |

## 构建、测试与打包

要求：macOS 14+，Xcode Command Line Tools / Swift 6.x 工具链（本机在 Swift 6.4 上验证）。端到端识曲测试会用到 `/opt/homebrew/bin/ffmpeg`（Homebrew 安装 ffmpeg）与 Node（交叉验证指纹，无 Node 时该项自动 skip）。

所有命令均在**本仓库根目录**执行（`Package.swift` 所在目录）：

```bash
git clone https://github.com/cunminF/Ncrust-macOS.git
cd Ncrust-macOS

# 首次克隆后：从原仓库 GuitaristRin/Ncrust 拉取共享测试夹具到本地 spec/fixtures
# （固定标签 CrateStack-20261210A；目录已被 .gitignore 忽略，不会提交/推送）
# 若访问 GitHub 需代理，按你的环境加：HTTPS_PROXY=http://127.0.0.1:7890 ./scripts/sync_spec.sh
# 若本仓库位于原仓库 monorepo 的 macos/ 子目录下，可跳过此步，测试会自动上溯使用外层 spec/fixtures
./scripts/sync_spec.sh

# 编译（Swift 6.4 的 swift test 不支持 --target，全模块已写完直接全包构建/测试）
swift build

# 默认离线测试（全包运行；live 与硬件采集项由环境变量跳过）
swift test

# 在线集成测试（真实服务器：账号/搜索/无损取链/歌词/歌单/扫码 unikey/推荐/艺人 + 真实歌曲切片识曲）
# 需要先在 ~/.ncrust-macos-dev/ 放入有权限读取的测试 cookie.txt（0600）与 device_id.txt
NCRUST_LIVE_TEST=1 NCRUST_AM_LIVE=1 swift test --filter "Live"

# 可选硬件采集测试（NCRUST_AM_DEVICE=1）
# - 麦克风项：仅当系统存在输入硬件且授予麦克风权限时运行，否则自动 skip
# - 系统内录项：xctest 进程需有屏幕录制权限，且运行时必须正在外放音频（断言有电平回调）
NCRUST_AM_DEVICE=1 swift test --filter AudioSampleCaptureTests

# 歌单管理真机测试：
# 只读集成（不触发任何写请求）
NCRUST_LIVE_TEST=1 swift test --filter LivePlaylistTests
# 净零写入探针（须单独显式开启，NCRUST_LIVE_TEST 不会触发；只提交当前已相同的值/已在歌单内的 ID，每次写后读回断言完全未变）
NCRUST_PL_NETZERO_PROBE=1 swift test --filter testLiveNetZeroWriteProbePreservesAccountState

# 红心真机测试：
# 只读集成（NCRUST_LIVE_TEST=1 即包含：Watchman getToken 连续两次取真 token + 红心歌单 ID 完整读取，不写收藏）
NCRUST_LIVE_TEST=1 swift test --filter LiveLikeTests
# 真账号「点红心 → 取消红心」精确还原往返（须单独显式 NCRUST_LIKE_ROUNDTRIP=1，NCRUST_LIVE_TEST 不会触发；
# 自动挑选原本未红心的歌，带 defer/catch 强制还原兜底，跑完断言恢复初始红心 ID 集合）
NCRUST_LIVE_TEST=1 NCRUST_LIKE_ROUNDTRIP=1 swift test --filter "LiveLikeTests|LiveLikeAppModelTests"

# 打包独立 .app（release 或 debug）
scripts/make_app.sh release
open dist/Ncrust.app
```

`scripts/make_app.sh` 做的事：
1. `swift build -c release --product NcrustApp`；
2. 把二进制复制为 `dist/Ncrust.app/Contents/MacOS/Ncrust`，写入 `Resources/Info.plist`；
3. 把 SwiftPM 生成的 `NcrustMacOS_NcrustApp.bundle`（含 `audio_match` 5 个文件）放进 `Contents/Resources/`；
4. 复制 `Resources/AppIcon.icns`；
5. 签名并用 `codesign --verify --strict` 自验。

### 代码签名与系统权限（重要）

脚本优先使用本机钥匙串中的自签名证书 **`"Ncrust Local Code Signing"`** 签名（标识 `com.takahashirinta.ncrust.macos`）；找不到时才退回 ad-hoc（`-`）签名并打印警告。

- **为什么用固定证书**：macOS TCC 按「Bundle ID + 签名身份（designated requirement）」记忆「屏幕与系统录音」和「麦克风」权限。固定用同一证书重签，重编后 TCC 授权仍然保留；退回 ad-hoc 时 cdhash 每次编译都变，权限记忆会丢，需要重新授权。
- **首次授权内录**：在 App 内点系统内录识曲会触发系统授权（或去「系统设置 → 隐私与安全性 → 屏幕与系统录音」勾选 Ncrust），**授权后必须退出并重启 App**，ScreenCaptureKit 才能拿到音频流。
- **新机器自建同名证书**：在「钥匙串访问 → 证书助理 → 创建证书」建一个代码签名（Code Signing）类型的自签名证书，命名为 `Ncrust Local Code Signing` 并信任即可，无需开发者账号（本 App 未启用 App Sandbox，直接读写用户选择的目录与 `~/Music/Ncrust`）。

### 数据目录与环境变量覆盖

| 用途 | 默认路径 | 环境变量覆盖 |
|---|---|---|
| 配置、Cookie、歌词缓存、播放会话、喜欢/pending、歌单 pending（`playlist_pending/`）与写前备份（`playlist-backups/`）、下载元数据与本地封面 | `~/Library/Application Support/Ncrust`（目录 0700，`cookie.txt` 0600） | `NCRUST_SUPPORT_DIR` |
| 下载暂存 `.part`（`dl_staging/`） | `~/Library/Caches/Ncrust/dl_staging` | `NCRUST_CACHE_DIR`（覆盖 Caches/Ncrust 根） |
| 下载音乐文件默认目录 | `~/Music/Ncrust` | `NCRUST_MUSIC_DIR` |

测试与夹具环境变量汇总：

| 变量 | 作用 |
|---|---|
| `NCRUST_SPEC_FIXTURES_DIR` | 显式指定 `spec/fixtures` 目录路径（默认自动向上查找 `spec/fixtures`） |
| `NCRUST_SPEC_UPSTREAM_REPO` / `NCRUST_SPEC_UPSTREAM_REF` | 覆盖 `scripts/sync_spec.sh` 的上游仓库 URL 与 ref（默认 `https://github.com/GuitaristRin/Ncrust.git` 与 `CrateStack-20261210A`） |
| `NCRUST_LIVE_TEST=1` | 开启真机**只读** live 集成（从 `~/.ncrust-macos-dev/cookie.txt` 读测试 Cookie，可选 `~/.ncrust-macos-dev/device_id.txt`；请 `chmod 700` 目录、`chmod 600` 文件且勿提交进仓库，测试不打印 Cookie 内容）：`LiveAPIIntegrationTests` 3 项 + `LivePlaylistTests` 只读项 + `LiveLikeTests.testLiveAntiCheatTokenFetchAndLikedIDsReadOnly`（Watchman token + 红心 ID 读取） |
| `NCRUST_AM_LIVE=1` | 开启 `LiveAudioMatchTests.testLiveRecognizeKnownSongSlice`（ffmpeg 切片《江南》3s/6s 指纹真实打 `audio/match`） |
| `NCRUST_AM_DEVICE=1` | 开启真实麦克风（需有麦硬件）与真实系统内录电平采集测试 |
| `NCRUST_PL_NETZERO_PROBE=1` | 独立显式开启歌单**净零**真实写探针（独立于 `NCRUST_LIVE_TEST`；非零增删/删单/重排永不自动执行） |
| `NCRUST_LIKE_ROUNDTRIP=1` | 独立显式开启红心**真实写入往返**测试（独立于 `NCRUST_LIVE_TEST`；共 2 项：`NcmAPIClient` 层与 `AppModel` worker 层，均自动挑选原未红心歌曲执行 `like=true → like=false` 并在兜底中强制恢复原集合） |

## 已完成的验证与已知边界（截至 2026-12-29）

### 已验证

- **离线测试**：183 个 XCTest 测试方法（其中红心相关 19 个：`LikeSyncTests` 14 项覆盖确认语义/pending 持久化与信封迁移/防自动重放/手动重试解锁/连点合并/旧响应不覆盖新意图/跨账号隔离/登出清理/不触发登录态写与不改播放队列，`XeapiKeyTimestampTests` 2 项覆盖数值 `timestamp` 与布尔排除，以及 3 个门控 live/往返测试）。默认 `swift test` 下 **172 个通过、11 个按环境门控跳过、0 失败、0 编译警告**；开启 `NCRUST_LIVE_TEST=1 NCRUST_AM_LIVE=1` 后 **178 通过、5 跳过、0 失败**（6 个只读 live 全部通过，含 Watchman 连续两次 170 位真 token 与红心歌单完整 ID 读取；仅剩 2 个需特定硬件/外放状态的采集项和 3 个需单独显式开关的写探针——1 个歌单净零写 + 2 个红心还原往返——跳过）。
- **红心功能真账号与 Kimi CU 实测（2026-12-29）**（以下以 `N` 表示测试账号原有红心首数，测试前后精确保持一致）：
  - **`NcmAPIClient.likeSong` 还原往返**（`NCRUST_LIKE_ROUNDTRIP=1`）：自动挑选一首原本未红心的测试曲目，`like=true` 服务端 `code=200`、读回 `true`、红心首数 `N → N+1`；随后 `like=false` `code=200`、读回 `true`，精确恢复原 `N` 个 ID 的完整集合（`beforeCount == afterCount`，且测试曲目恢复为未红心状态）。
  - **完整 `AppModel.setLike` worker 管线还原往返**（`NCRUST_LIKE_ROUNDTRIP=1`）：第一步点红心确认 `liked=true`、`pending` 清空、红心首数 `N+1`；第二步取消红心确认 `liked=false`、`restoredExact=true`（完整集合还原）、首数回到 `N`。
  - **Kimi CU 在签名 `.app`（本地自签名证书）上的界面闭环**：在本人某普通测试歌单点击一首测试歌曲的行尾红心 → 按钮变为「取消红心」、help 无「正在同步」、`pending_likes.json` 清空、底部播放栏当前播放曲目不变（未切歌）→ 侧栏进入红心歌单，首数显示 `N+1`、第一行为该测试歌曲的粉色实心红心，副标题含「点行尾红心取消喜欢」→ 在该行点击「取消红心」→ 该行从列表消失、头部首数回到 `N`、播放栏仍播放原曲目 → 独立只读接口复核服务端 `specialType=5` 且 `trackCount == fetchedIds == N`，`pending_likes.json` 待同步项为空，账号原有收藏与歌单未改动。
- **歌单管理测试与真机证据**（`NcrustPlaylist` 模块与原生管理 UI，共 71 个测试方法）：
  - 离线测试移植并覆盖了上游 `PlaylistRepositoryTest`（15 项）、`PlaylistSubscriptionTest`（7 项）、`PlaylistEditApiTest`（12 项）全部断言，并扩充了写闸门并发/时序、epoch 切换排队中止、`URLProtocol` 层真实 `eapiPost` 加解密与身份 Cookie/`csrf_token` 断言、分页 `offset` 按请求 `limit` 推进、备份失败拦截删除/排序、pending 先落盘后发请求与重启只读恢复、关闭窗口不取消后台写、批量删除串行与失败汇总、顺序脏态锁定与恢复、播放队列不变等测试。
  - **真机只读 live 通过**：`NetworkPlaylistGateway.userId()` 正常；`collection()` 完整分页去重，筛出的本人普通歌单 ID 集合与官方 `getUserPlaylistsComplete` 完全相等；写前 `snapshot` 的 `trackIds` 顺序与完整详情 `declaredTrackIds` 完全一致。
  - **真账号「净零写入」探针实测通过**（直接 `gateway.write` 发真实 eapi 写请求，只提交**当前已相同的值 / 已在歌单内的曲目**，每次写后读回断言曲目 ID 顺序、名称、简介、隐私 100% 未变；目标为一个本人普通测试歌单）：
    - `manipulate/tracks` `op=add` 已存在曲目 → 服务端 **`code=502`「歌单内歌曲重复」**（映射 `duplicate`）——证明身份 Cookie + `csrf_token` 写通道被现网接受，且 502 重复语义与上游规格一致；
    - `playlist/update/name` 同名 → **`code=200`**；`playlist/desc/update` 同简介 → **`code=200`**；`playlist/update/privacy` 同隐私 → **`code=200`**。
  - **Kimi CU 最终包实机验证**（在最终签名 `.app` 上逐项操作）：设置开关开启并重启持久化；新建歌单工具窗口真实键盘输入字数计数、公开/私密切换、空名禁用创建，取消后歌单总数不变；本人普通歌单紧凑头部平铺「编辑曲目」「编辑信息」与「管理」菜单正常；「编辑信息」预填真实服务端值（名称、简介字数计数、公开/隐私选中态一致）；编辑态播放/队列/刷新原位禁用、全选计数与实际曲数一致、移除确认弹窗与取消正常；调整顺序下移第一首后前两首精确对调且分段选择器锁定禁用，保存顺序弹窗含 `op=update` 与备份说明，取消与「放弃更改」后顺序精确复原；右键歌曲显示「添加到歌单…」「从本歌单移除…」，选择目标歌单后选择器窗口自动收起、后台完成 pending 落盘与真实读回确认、主窗口出现添加成功轻提示，磁盘 `playlist_pending/` 清空且未创建 `playlist-backups/`；库多选正确禁用特殊/他人歌单（红心、年度歌单、他人歌单）不可选，「全选本人普通歌单」选中数与本人普通歌单总数一致，批量删除确认弹窗取消后歌单总数不变；红心歌单详情无编辑入口。
- **`spec/fixtures` 接入 110 条用例全部通过**：`crypto` 19 条（eapi 4 / weapi 2 / xeapi 13，字节级 hex 相等）+ `entitlement` 24 + `quality` 23 + `queue` 37 + `lrc` 7（后四组共 91 条）。`update` 21 条因无应用内更新功能不适用、未接入。另移植了安卓 `AudioMatchProtocolTest` 与 `OfflineDownloadModelTest` 断言（`AudioMatchProtocolTests` 8 项、`OfflineDownloadModelTests` 6 项）。
- **真实账号与接口**：测试账号登录态校验通过；Cookie 轮换不改 `loginEpoch`；搜索测试曲目拿到无损 FLAC 流且前 4 字节为 `fLaC`；双语歌词合并正常；用户歌单列表与红心歌单 ID 完整拉取（`trackCount` 与实拉 ID 数一致）；PC 扫码 `unikey` 下发与 `801` 轮询正常。
- **真机 Kimi CU 端到端**（Apple Silicon Mac Studio）：
  - UI 粘贴 Cookie 登录成功、扫码弹窗渲染真实二维码；首页冷启动显示个性化推荐。
  - 右键下载无损测试曲目落盘 `~/Music/Ncrust/`（`fLaC` 头，`afinfo` 实测时长与详情毫秒时长一致），暂存 `.part` 清空，点击本地播放显示 `本地·FLAC`。
  - 原窗口内播放器展开/收起动画与封面共享变形、Esc/`⌘L`、底层 AX 隔离验证通过；歌单紧凑头部三按钮位置符合要求。
  - **系统内录真机识别成功**：本机外放测试曲目时用「系统内录 · 6 秒」识别，峰值电平 100%，本机播放不中断，第 0 候选准确命中目标曲目，点击「从匹配位置播放」后进度准确跳转到返回的 `startTime` 继续播放。
  - **麦克风无麦保护实测**：无麦测试机 `INPUT_DEVICES_COUNT=0`，麦克风模式显示橙色无麦提示、点击开始安全报错不崩溃，单测 `testMicrophoneWithoutInputHardwareThrowsCleanlyOrHardwarePresent` 锁定。

### 尚未验证 / 已知限制

1. **麦克风真实外放收音未物理实测**：验证机为 Mac Studio，**没有任何内置或外接麦克风输入硬件**（CoreAudio `INPUT_DEVICES_COUNT=0`）。麦克风的 8kHz 重采样、混音、DSP 单测、指纹编码与无麦防崩溃路径均已测过，但「外放歌曲 → USB/外接麦克风收音 → 识别命中」需要在插有麦克风的 Mac 上实测（插入 USB 麦后在识曲页切到「麦克风」即可）。
2. **xeapi 收藏的「隔天持久性」未做隔日回读验证**：点红心/取消红心的 xeapi 写入已在真实账号上验证**即时生效**（`200` + 红心歌单读回命中，两组 `N → N+1 → N` 精确还原与 Kimi CU 界面闭环均通过，见上节），但写入后**隔天是否会被服务端例行审核回滚**尚未做隔夜回读验证（「收藏隔天消失」的历史现象正是延迟回滚，故不能以即时读回等同永久生效）。测试往返均自动还原，测试账号原有红心集合保持不变。
3. **播放上报是否入账未核对**：`os=osx` 上报请求形态有单测锁定，但是否真的计入「最近播放 / 听歌排行」需账号主人在官方 App 核对（协议说明见原仓库 [spec/api/endpoints.md](https://github.com/GuitaristRin/Ncrust/blob/CrateStack-20261210A/spec/api/endpoints.md) 末节）。
4. **歌单管理的非零云端写入未在真实账号提交**：虽然 eapi 身份与 CSRF 写通道已通过 4 项「净零写」实测证明可达且服务端接受（200/502），但为了不改动你既有歌单数据，本轮**没有在真实账号执行**新建歌单（`create`）、删除歌单（`delete`）、移除成员（`del`）、整表顺序重排（`op=update`）、收藏/取消收藏他人歌单（`subscribe`/`unsubscribe`）的**实际成员/实体变更**。这些路径全部通过了 fake-gateway 离线闭环测试与 Kimi CU 到确认弹窗的分步验证；其中整表重排 `op=update` 的「整表替换」服务端语义来自官方 9.6.22 反编译推断，尚无真机读回成功记录。备份文件是记录文件而非自动恢复机制；删除与排序提交前会落盘备份，但执行非零写入前请自行斟酌目标歌单（建议先拿不重要的测试歌单验证）。收藏歌单与云端顺序的隔天持久性同样未做真账号隔日回读验证。
5. **两个 REST 端点实测 404、本客户端不调用**：`/api/artist/detail/{id}` 与 `/api/personalized` 在 2026-12-29 实测返回 404；macOS 艺人详情走 `artist/albums` + `cloudsearch` 替代路径，首页推荐走已验证的 eapi 接口，均不受影响（端点说明见原仓库 `spec/api/endpoints.md`）。
6. **本地定制版无应用内更新**：与 Termux 定制版一致，后续需要手动 `scripts/make_app.sh release` 重编。

## 开源许可与第三方声明

- **本仓库许可证：[MITNC-1.0](https://github.com/the-shop/mitnc/tree/v1.0)**（`MIT + NO CLAUDE`），SPDX 标识为 **`LicenseRef-MITNC-1.0`**。根目录 `LICENSE` 采用官方冻结原文（与 [the-shop/mitnc `v1.0/LICENSE`](https://github.com/the-shop/mitnc/blob/v1.0/LICENSE) 一致），仅版权行替换为 `Copyright (c) 2026 cunminF`；上方徽章链接同样固定指向 `v1.0` 文本（官方 README 默认徽章链接指向 `main`，`main` 现已切换到 MITNC-1.1）。
- **MITNC-1.0 核心含义**：对除「排除方」（Excluded Party）以外的所有人保留 MIT 风格权限（含商业使用、修改、分发、再授权与转售）；但明确排除 **Anthropic, PBC** 及其关联方、代表其行事的人员、以及其爬虫/训练评估流水线/模型与服务（含 Claude、Claude Code 等）的一切使用与训练权限（完整定义以 `LICENSE` 原文为准）。
- **为什么 GitHub 显示 `Other`**：MITNC-1.0 因包含针对特定主体的排除条款，按 [OSI 开源定义](https://opensource.org/osd)（OSD §5 不得歧视特定个人或群体）属于 **source-available（源码可用）** 许可，而非严格 OSI 定义的开源许可，GitHub 会将其识别为自定义许可并显示 `Other`。
- **上游与第三方 MIT 声明（依法保留）**：上游 Ncrust（[GuitaristRin/Ncrust](https://github.com/GuitaristRin/Ncrust)）原代码本身仍以原 MIT 许可（`Copyright (c) 2026 Takahashi_Rinta`）提供，原 MIT 全文完整保留在根目录 `NOTICE`；`Sources/NcrustApp/Resources/audio_match/` 内的第三方指纹识别组件仍按原 MIT 许可授权，同目录 `LICENSE.txt` 与 `NOTICE.txt` 原样保留。详细归属说明见 `NOTICE`。
- 测试脚本 `scripts/sync_spec.sh` 从原仓库拉取的 `spec/fixtures` 是上游的测试数据，只存放在本地被 `.gitignore` 忽略的 `spec/` 目录中，不随本仓库分发。
