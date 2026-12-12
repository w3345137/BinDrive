<p align="center">
  <img src="docs/screenshots/app-icon.png" width="96" height="96" alt="BinDrive Icon" />
</p>

<h1 align="center">BinDrive</h1>

<p align="center">
  原生 macOS 群晖（Synology）NAS 同步客户端与一站式菜单栏效率套件
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-macOS%2014%2B%20%7C%20iOS-black?style=flat-square" alt="Platform" />
  <img src="https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6" />
  <img src="https://img.shields.io/badge/Go-1.26.6%2B-00ADD8?style=flat-square&logo=go&logoColor=white" alt="Go" />
  <img src="https://img.shields.io/badge/license-MIT-green?style=flat-square" alt="License" />
</p>

---

**BinDrive** 是一款基于 Apple 原生 **File Provider** 框架打造的 Synology NAS 云盘客户端，同时将日常高频的 macOS 桌面效率工具（菜单栏收纳、实时系统监控、输入法按应用自动切换、鼠标平滑滚动优化、时间机器快捷控制、全局 `⌘Space` 搜索与剪贴板历史）整合进同一个克制极简的菜单栏面板中。

---

## Build 960 更新

Finder 读写请求共用一次性回调，取消和成功并发到达时仅交付一次。历史导入的来源解析独立于日常请求。文件活动按持久化修订号生成增量，旧时间戳游标会触发完整枚举。清理程序保留含上传正文、未知文件或链接的快照。

### Build 959 更新

- Finder 新建、改名、编辑和删除共用写入权限判断。普通同步运行索引投影、远端变更、目录发现和操作派发。迁移任务单独启用。
- 同步账本保留处理迟到事件所需的版本证据。受阻请求按退避时间轮转，前一页的任务不会长期垄断队列。
- 合并下载按实际交付结果记账。看板区分后台核对异常和文件传输失败。外网开关按进程实例回收连接状态。
- NAS 移动文件时允许无关小文件提交。重新获取写锁超时后，原操作可用同一请求续接。保护副本按操作和版本复用。
- iPhone 离线文件先写入独立路径，再原子发布索引。搜索保留可用来源的结果，时间机器命令超时后可重新刷新。
- 源码版通过“查看源码更新”进入提交记录，不依赖私有安装包或 Sparkle 更新源。签名、服务配置和设备身份由使用者提供。

## 核心特性

### 1. 原生 Finder NAS 云盘（File Provider）
- **本地目录分页**：采用本地 SQLite 目录索引 + 按需增量校准，Finder 浏览目录无需等待全量网络扫描。
- **三态文件与原生徽标**：清晰区分云端占位、本机已下载与同步/异常状态；右键即可「下载到本地（保留本地）」或「释放空间（物理驱逐为 dataless 占位）」。
- **局域网直连 + 内嵌 Tailscale 组网**：支持局域网 HTTPS 直连与内嵌 `tsnet`（官方 `tailscale.com/tsnet`）公网加密穿透，无需系统 VPN 或修改系统路由，支持 TLS 证书固定（TOFU）。
- **崩溃安全同步内核（SyncKernel）**：基于事务操作账本、不可变正文保护、现态收敛对账与幂等 Outbox 设计，防止弱网重传或并发编辑覆盖远端原件；后台自动回收历史保护缓存、裁剪已归档发现/基线记录，并提供 `--compact-databases` 离线压缩校验工具。
- **移动端伴侣（iOS）**：内置二维码扫码配对，提供 `client/BinDriveiOS` 与 `client/Bridge`（gomobile），随时在手机端浏览与预览 NAS 文件。

### 2. 一体化 macOS 菜单栏效率套件
- **首页监控与菜单栏收纳**：可视化拖拽管理菜单栏图标（始终显示 / 隐藏收纳区，支持左键/右键镜像菜单）；3×2 实时监控墙（CPU / GPU / 内存 / 硬盘 / 网络 / 电源）与外接显示器 DDC/CI 亮度调节。
- **输入法自动切换**：设置默认中文输入法，并为终端、IDE 等应用配置英文（ABC）例外列表，切窗自动校正。
- **鼠标滚动优化**：仅接管物理鼠标滚轮（触控板保持原生），提供「轻快 / 顺滑 / 精准」三档预设、滑块微调与按应用例外规则。
- **时间机器（Time Machine）**：页头一键开始/停止备份、实时展示复制进度/速度/剩余时间、查看完整历史备份时间点。
- **全局搜索与剪贴板历史（`⌘Space`）**：检索本机应用、本机文件与 NAS 全量目录；支持 `in 关键词` 正文搜索、本地 JSON 自定义搜索扩展，以及随窗展示的最近 20 条文本/图片剪贴板历史。

---

## 界面预览

### NAS 云盘主看板
> 莫兰迪低饱和轻现代风格，顶部单行呈现 NAS 空间使用情况与本机已下载空间，外网链路折叠进页头胶囊，主视觉留给高密度单行文件活动列表（支持「全部 / 仅看异常」筛选与异常一键重试）。

<p align="center">
  <img src="docs/screenshots/nas-dashboard.png" width="580" alt="BinDrive NAS 云盘看板" />
</p>

### 首页 · 菜单栏收纳与系统监控
> 全 6 页签统一 `546 × 520` 固定高度，切换页签零跳动；首页一屏完整呈现菜单栏收纳条、3×2 系统监控墙与显示器亮度控制。

<p align="center">
  <img src="docs/screenshots/home-dashboard.png" width="580" alt="BinDrive 首页监控与菜单栏收纳" />
</p>

### 四大桌面效率工具
> 输入法切换、鼠标滚动优化、时间机器管理、全局搜索与剪贴板历史均遵循同一极简视觉体系，并可在首页「功能开关」中按需独立启停。

<p align="center">
  <img src="docs/screenshots/utilities-overview.png" width="840" alt="BinDrive 桌面效率工具合集" />
</p>

---

## 系统架构

```text
┌─────────────────────────────────────────────────────────────────────────┐
│                             macOS Desktop                               │
│  ┌──────────────┐     ┌────────────────────────┐     ┌───────────────┐  │
│  │    Finder    │◄───►│ BinDrive File Provider │◄───►│  MenuBar App  │  │
│  │  (CloudRoot) │     │    (Swift 6 / AppEx)   │     │ (SwiftUI 6页)  │  │
│  └──────────────┘     └───────────┬────────────┘     └───────┬───────┘  │
│                                   │                          │          │
│                       ┌───────────▼──────────────────────────▼───────┐  │
│                       │     SyncKernel + MetadataStore (SQLite)      │  │
│                       └──────────────────────┬───────────────────────┘  │
└──────────────────────────────────────────────┼──────────────────────────┘
                                               │ LAN HTTPS / Embedded tsnet
                                               ▼
                        ┌──────────────────────────────────────────────┐
                        │                 Synology NAS                 │
                        │   FileStation API  ·  nas-indexer  ·  syncd  │
                        └──────────────────────────────────────────────┘
```

---

## 仓库目录结构

| 路径 | 说明 |
| --- | --- |
| `client/BinDrive/` | macOS 主应用、File Provider 扩展、`SharedCore`、`Authentication`、资源与测试套件 |
| `client/SyncKernel/` | 跨模块 Swift Package：状态机、操作账本、幂等 Outbox 与内核单元测试 |
| `client/TailscaleHelper/` | 基于 `tailscale.com/tsnet` 的内嵌 Go 网络助手（仅监听本机回环端口） |
| `client/Bridge/` | 面向移动端的 `gomobile` 共享核心（`tsnet` + FileStation 客户端） |
| `client/BinDriveiOS/` | iOS SwiftUI 客户端源码与测试 |
| `client/BinDriveStore/` | Mac App Store 沙盒版工程配置与资源 |
| `services/nas-indexer/` | 运行在 NAS 端的 Go 目录索引器（生成全量/增量 SQLite 清单） |
| `services/nas-sync-core/` | 运行在 NAS 端的 Go 同步服务端（`cmd/bindrive-syncd`） |

---

## 环境要求与构建指南

### macOS

使用 Xcode、XcodeGen、Swift 6 和 Go 1.26.6 或匹配各模块 go.mod 的工具链。先构建嵌入式网络助手，再生成工程。以下测试使用临时数据，不要求签名或真实 NAS。

```bash
(cd client/TailscaleHelper && go build -mod=readonly -o ../BinDrive/Resources/bindrive-tsnet .)
xcodegen generate --spec client/BinDrive/project.yml
xcodebuild test -jobs 2 -project client/BinDrive/BinDrive.xcodeproj \
  -scheme BinDriveTests -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
swift test -j 2 --package-path client/SyncKernel
python3 -B -m unittest discover -s client/BinDrive/Tests -p 'test_*.py'
```

签名使用前，替换工程配置和 BinDrivePaths.swift 中的 YOUR_TEAM_ID，并配置自己的 App Group、钥匙串和 File Provider 权限。请使用独立的测试域，不要用示例工程覆盖正在同步的安装。

### iOS

```bash
bash client/Bridge/scripts/build-ios.sh
xcodegen generate --spec client/BinDriveiOS/project.yml
```

用 Xcode 打开 BinDriveMobile 工程，选择模拟器运行测试。基础工程不包含可选的 MobileVLCKit。真机配对需独立配置服务地址和设备凭据。

### Go 与 NAS

```bash
(cd client/Bridge && go test ./...)
(cd client/TailscaleHelper && go test ./...)
(cd services/nas-indexer && go test ./...)
(cd services/nas-sync-core && go test ./...)
```

NAS 文件系统与并发恢复用例需要在 Linux 中执行。跨客户端用例需显式提供隔离测试环境。详情见 [NAS 协议与验证](services/nas-sync-core/README.md)。

### 连接与数据保护

优先使用可用的直连路径。网络受限时，组网可能使用加密中继并产生中继流量。公开源码使用通用组网配置。请勿将密钥、数据库、个人路径或真实上传正文提交到公开仓库。回退程序与恢复账本是两项独立操作，恢复旧账本前必须核实最新回执和未上传内容。

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。第三方组件（如 Sparkle、Tailscale `tsnet` 等）遵循各自的开源许可证，详见 `client/BinDrive/Resources/ThirdPartyNotices.txt`。
