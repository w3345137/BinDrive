# BinDrive Mobile Bridge（iOS / Android 共享核心）

同一份 Go 代码通过 gomobile 绑定到两个平台，所有 NAS 协议、Tailscale 组网、会话、
下载与流式播放逻辑只在这里实现一次；Swift / Kotlin 层只做界面和本地存储。

- iOS：`scripts/build-ios.sh` → `client/BinDriveiOS/Frameworks/Mobile.xcframework`（`import Mobile`）
- Android：`scripts/build-android.sh` → `client/BinDriveAndroid/app/libs/mobile.aar`（待创建）

## 连接模型

手机端用进程内 tsnet 节点加入 Tailscale（每台手机独立身份，不复用桌面端凭据），
再经 Tailnet 访问群晖 DSM FileStation HTTPS API。除 Tailscale 控制面登录外，
所有流量端到端加密，不经第三方服务器。

## 导出 API（gobind 生成，双端一致）

| 方法 | 说明 |
| --- | --- |
| `NewClient(stateDir)` | 创建客户端；`stateDir` 持久化 Tailscale 节点状态，App 私有目录下子目录（iOS：`Application Support/Tailscale`，Android：`filesDir/tailscale`） |
| `Start()` / `Close()` | 启停 tsnet 节点 |
| `Status()` | 返回 JSON：`{"state":"Running\|NeedsLogin\|...","authURL":"..."}`；`authURL` 非空时需在浏览器完成 Tailscale 授权 |
| `Configure(peer, serverName, root)` | `peer` 为 `Tailscale地址:HTTPS端口`；`serverName` 为 NAS 证书域名（校验 TLS，防中间人）；`root` 为共享目录绝对路径，之后所有文件路径被限制在该目录内 |
| `Login(account, password, otp)` | 群晖登录，`otp` 可空；会话保存在内存，重启 App 需重新登录（密码由各平台安全存储保管） |
| `List(path, offset)` | 分页列目录（每页 200），返回 FileStation 原始 JSON：`{"data":{"files":[{name,path,isdir,additional:{size}}],"total":N}}` |
| `Download(path, destination, expected, progress)` | 原子下载（`.partial` 临时文件 + 重命名），校验字节数；`progress.update(completed, total)` 节流回调 |
| `Cancel()` | 取消当前下载 |
| `StreamURL(path)` | 返回 `http://127.0.0.1:端口/<随机token>/<文件名>?path=...`，供 AVPlayer / ExoPlayer 流式播放，支持 Range 拖动；token 防本机其他应用访问 |
| `CacheKey(input)` | SHA-256 十六进制，作为离线缓存的目录名/主键 |

## 双端必须一致的平台层约定

- **凭据 key**：`peer + "|" + serverName + "|" + account`（iOS 存 Keychain `com.workbuddy.bindrive.ios.nas`，Android 用 Keystore/EncryptedSharedPreferences；Android 改 service 名为 `com.workbuddy.bindrive.android.nas`，仅本机可读即可）。
- **离线缓存 key**：`CacheKey(credentialKey + "|" + 远程路径)`；文件落盘在 `缓存根/<key>/<文件名>`。
- **离线索引**：缓存根下 `index.json`，数组元素 `{id, name, remotePath, localPath, size, savedAt}`；`savedAt` 为 ISO8601；`localPath` 相对缓存根。原子写入（临时文件 + rename）。
- **缓存根位置**：iOS `Application Support/Offline`（`isExcludedFromBackup = true`）；Android `filesDir/offline`（排除自动备份）。文件受系统空间清理策略保护由平台层负责，Bridge 不管。
- **排序**：目录在前、名称 `localizedStandardCompare`（Android 用 `Collator` 本地化比较），与服务器 `sort_by=name` 分页顺序只在客户端重排当前已加载页。
- **错误语义**：`error` 文本直接面向用户（中文）；会话失效报「NAS 会话已失效，请重新连接」，平台层收到后回到登录页。

## 手机端配对（扫码，iOS / Android 统一）

- **机制**：Mac 版 BinDrive 的 NAS 页「手机配对」按钮临时监听 Wi-Fi TCP 端口，
  手机与 Mac 在同一 Wi-Fi 时扫码连接；不依赖 iCloud 或腾讯云中继。
- **二维码 v2**：JSON `{"bindrivePair":2,"host","port","ticket","publicKey","expiresAt"}`。
  `expiresAt` 为 Unix 秒。只含 Mac 局域网地址、随机一次性票据和 Curve25519 公钥，**不含 NAS 密码或
  Tailscale 授权密钥**；120 秒过期，领取一次后监听器关闭。
- **领取**：手机生成独立 Curve25519 密钥对，发一行 JSON
  `{"proof","publicKey"}`，其中 `proof=HMAC-SHA256(ticket,publicKey)`，票据不在
  局域网中明文发送；Mac 验证后以 ECDH/HKDF/AES-GCM 加密
  `{"bindrivePair":1,"peer","serverName","root","account","password","authKey"?,"lanPeer"?}`，
  回一行 `{"sealedPayload":"base64"}`。手机通过二维码里的 Mac 公钥验证并解密，
  再把 NAS 密码存本机 Keychain。Android 后续沿用同一线协议。
- **组网授权**：Mac 配置 Tailscale OAuth `auth_keys` 与手机设备标签后，配对前
  现铸一次性、非 ephemeral、10 分钟有效且预授权的设备 key；手机节点身份独立
  持久化，成功入网后从 Keychain 删除一次性 key。OAuth 未配好时，局域网扫码
  仍可完成 NAS 设置导入和同网访问；外网需单独完成 Tailscale 授权。
- **旧版兼容**：iOS 暂时仍能识别 v1 明文二维码，用于与旧 Mac 版本配对；
  新 Mac 只展示 v2。
  `lanPeer` 为局域网 NAS 地址，手机同网时经 `SetDirectPeer` 直连，
  TLS 仍按 serverName 校验；外网回落到 Tailscale。
- **peer**：取 Mac 端 Tailscale 目标地址（nas-target.txt）；未配置外网访问时
  退化为局域网地址（手机与 NAS 需同网）。
- **视频跳转路径**：VLC 的新 Range 请求可能创建新 TCP。若配对带有 NAS 局域网地址，
  Bridge 在同子网时同步探测，失败结果缓存 30 秒；非同子网先走 Tailnet，
  同时后台探测局域网地址以兼容跨网段可路由的网络。这样进度跳转不必等待
  不可达的家中地址，后续连接仍能在已证实直连可用时使用它。
- **iOS**：先验证 v2 邀请、领取解密、再由 `MobilePairing.parse` 校验设置并连接，
  密码存本机钥匙串（service `com.workbuddy.bindrive.ios.nas`，account 为
  `peer|serverName|account`）。
- **Android**：用系统相机或 ML Kit 扫码，解析同一 JSON，密码存 Keystore。
- **不传输**：Tailscale 节点身份（每台设备独立授权，安全设计如此）。

## 安全边界

- 路径校验：`filepath.Clean` 后必须等于 `root` 或以 `root + "/"` 为前缀，拒绝 `..` 与 NUL。
- TLS 始终校验证书（`ServerName` 必填），禁止重定向到其他主机。
- 流式代理只监听 `127.0.0.1`，URL 内含 128 位随机 token，且每次请求重新做路径鉴权。
- Progress 回调只上报字节数，不携带文件内容或凭据。
