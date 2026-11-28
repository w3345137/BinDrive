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
  <img src="https://img.shields.io/badge/Go-1.22%2B-00ADD8?style=flat-square&logo=go&logoColor=white" alt="Go" />
  <img src="https://img.shields.io/badge/license-MIT-green?style=flat-square" alt="License" />
</p>

---

**BinDrive** 是一款基于 Apple 原生 **File Provider** 框架打造的 Synology NAS 云盘客户端，同时将日常高频的 macOS 桌面效率工具（菜单栏收纳、实时系统监控、输入法按应用自动切换、鼠标平滑滚动优化、时间机器快捷控制、全局 `⌘Space` 搜索与剪贴板历史）整合进同一个克制极简的菜单栏面板中。

---

## 核心特性

### 1. 原生 Finder NAS 云盘（File Provider）
- **随时秒开百万级目录**：采用本地 SQLite 目录索引 + 按需增量校准，Finder 浏览目录无需等待全量网络扫描。
- **三态文件与原生徽标**：清晰区分云端占位、本机已下载与同步/异常状态；右键即可「下载到本地（保留本地）」或「释放空间（物理驱逐为 dataless 占位）」。
- **局域网直连 + 内嵌 Tailscale 组网**：支持局域网 HTTPS 直连与内嵌 `tsnet`（官方 `tailscale.com/tsnet`）公网加密穿透，无需系统 VPN 或修改系统路由，支持 TLS 证书固定（TOFU）。
- **崩溃安全同步内核（SyncKernel）**：基于事务操作账本、不可变正文保护、现态收敛对账与幂等 Outbox 设计，防止弱网重传或并发编辑覆盖远端原件；后台自动回收历史保护缓存、裁剪已归档发现/基线记录，并提供 `--compact-databases` 离线压缩校验工具。
- **移动端伴侣（iOS）**：内置二维码扫码配对，提供 `client/BinDriveiOS` 与 `client/Bridge`（gomobile），随时在手机端浏览与预览 NAS 文件。

### 2. 一体化 macOS 菜单栏效率套件
- **首页监控与菜单栏收纳**：可视化拖拽管理菜单栏图标（始终显示 / 隐藏收纳区，支持左键/右键镜像菜单）；3×2 实时监控墙（CPU / GPU / 内存 / 硬盘 / 网络 / 电源）与外接显示器 DDC/CI 亮度调节。
- **输入法自动切换**：设置默认中文输入法，并为终端、IDE 等应用配置英文（ABC）例外列表，切窗自动校正。
- **鼠标滚动优化**：仅接管物理鼠标滚轮（触控板保持原生），提供「轻快 / 顺滑 / 精准」三档预设、滑块微调与按应用例外规则。
- **时间机器（Time Machine）**：页头一键开始/停止备份、实时展示复制进度/速度/剩余时间、查看完整历史备份时间点。
- **全局搜索与剪贴板历史（`⌘Space`）**：毫秒级检索本机应用、本机文件与 NAS 全量目录；支持 `in 关键词` 正文搜索、本地 JSON 自定义搜索扩展，以及随窗展示的最近 20 条文本/图片剪贴板历史。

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

### 依赖环境
- **macOS 14.0+**（Apple Silicon 或 Intel）
- **Xcode 16+**（Swift 6.0）
- **XcodeGen**（`brew install xcodegen`）
- **Go 1.22+**（用于构建 `TailscaleHelper` 与 NAS 端 Go 服务）

### 1. 生成 Xcode 工程并运行单元测试

首次克隆后，请先根据需要调整 `client/BinDrive/project.yml` 中的 `DEVELOPMENT_TEAM`（将 `YOUR_TEAM_ID` 改为你自己的 Apple Developer Team ID，纯跑单元测试无需签名）：

```bash
# 生成 macOS Xcode 工程
xcodegen generate --spec client/BinDrive/project.yml

# 运行完整 macOS 单元测试（Core + Auth + MenuBarApp）
xcodebuild -project client/BinDrive/BinDrive.xcodeproj \
  -scheme BinDriveTests \
  -configuration Debug \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO test

# 运行 SyncKernel Swift Package 测试
(cd client/SyncKernel && swift test)

# 运行 Go 组件测试
(cd client/TailscaleHelper && go test ./...)
(cd services/nas-indexer && go test ./...)
```

### 2. 编译内嵌 Tailscale 网络助手（可选，用于外网穿透）

```bash
cd client/TailscaleHelper
go build -o ../BinDrive/Resources/bindrive-tsnet .
```

### 3. 本地签名运行

1. 在 `client/BinDrive/project.yml`、`client/BinDrive/Sources/SharedCore/BinDrivePaths.swift` 中将 `YOUR_TEAM_ID` 替换为你的 Apple Developer Team ID（File Provider 扩展与 App Group 需要有效的签名身份）。
2. 重新执行 `xcodegen generate --spec client/BinDrive/project.yml`。
3. 使用 Xcode 打开 `client/BinDrive/BinDrive.xcodeproj` 并运行 `BinDrive` Scheme，首次打开菜单栏即可通过向导填写 NAS 地址、账号与共享文件夹。

---

## 隐私与安全设计

- **零第三方云中转**：所有文件元数据与正文仅在你的 Mac、iPhone 与自有 Synology NAS 之间传输；源码中不包含任何硬编码凭据、私人服务器地址或遥测上报。
- **TLS 证书固定（TOFU）**：首次连接 NAS 时固定服务器证书 SHA-256 指纹，证书变更时暂停同步并提示核对新指纹后再重新信任。
- **最小权限边界**：辅助功能权限仅用于菜单栏图标管理与鼠标滚轮平滑；完全磁盘访问权限仅用于读取系统时间机器备份历史；剪贴板历史默认可独立开关并随时一键清空。

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。第三方组件（如 Sparkle、Tailscale `tsnet` 等）遵循各自的开源许可证，详见 `client/BinDrive/Resources/ThirdPartyNotices.txt`。
