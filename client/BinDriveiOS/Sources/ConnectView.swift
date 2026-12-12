import SwiftUI

/// 首次配置与登录：Tailscale 组网状态 + 群晖 NAS 凭据。
/// 推荐路径是「扫码配对」：Mac 版 BinDrive 的 NAS 页二维码一扫即可。
struct ConnectView: View {
    @EnvironmentObject private var model: AppModel
    @State private var password = ""
    @State private var otp = ""
    @State private var scanning = false
    @State private var showingOffline = false
    @State private var manualSetup = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            Form {
                if !model.visibleOffline.isEmpty {
                    Section { Button("打开已下载文件") { showingOffline = true } }
                }
                Section {
                    Button {
                        scanning = true
                    } label: {
                        Label("扫描 Mac 上的配对码", systemImage: "qrcode.viewfinder")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(model.busy || model.reconnecting || model.pairingStatus != nil)
                    if let status = model.pairingStatus {
                        HStack(spacing: 10) { ProgressView(); Text(status) }
                            .font(.subheadline)
                    } else {
                        Text("在 Mac 版 BinDrive 的 NAS 页面打开配对码。首次扫码会导入 NAS 设置，并为手机建立独立连接。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("先看看界面") { model.enterDemo() }
                            .frame(maxWidth: .infinity)
                    }
                } header: { Text("从 Mac 配对") }
                Section {
                    if !model.settings.peer.isEmpty && !model.settings.serverName.isEmpty {
                        Button {
                            Task { await model.reconnect() }
                        } label: {
                            if model.busy || model.reconnecting { ProgressView() } else { Label("使用已保存设置重新连接", systemImage: "arrow.clockwise") }
                        }
                        .disabled(model.busy || model.reconnecting)
                    }
                    Text(model.connectionStatus).font(.footnote).foregroundStyle(.secondary)
                    DisclosureGroup("手动连接与排障", isExpanded: $manualSetup) {
                        Label(model.network, systemImage: model.authURL != nil ? "exclamationmark.shield" : "shield")
                        if let url = model.authURL {
                            Button("打开 Tailscale 授权页面") { openURL(url) }
                            Button("我已完成授权，刷新状态") { Task { await model.refreshNetwork() } }
                        }
                        Button("生成连接诊断") { Task { await model.exportDiagnostics() } }
                        if let url = model.diagnosticsURL { ShareLink("导出连接诊断", item: url) }
                        TextField("NAS 地址（Tailscale IP:端口）", text: $model.settings.peer)
                            .disabled(model.busy || model.reconnecting || model.pairingStatus != nil)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("HTTPS 证书域名", text: $model.settings.serverName)
                            .disabled(model.busy || model.reconnecting || model.pairingStatus != nil)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("共享目录，如 /share", text: $model.settings.root)
                            .disabled(model.busy || model.reconnecting || model.pairingStatus != nil)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("NAS 账号", text: $model.settings.account)
                            .disabled(model.busy || model.reconnecting || model.pairingStatus != nil)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("密码", text: $password)
                            .disabled(model.busy || model.reconnecting || model.pairingStatus != nil)
                        SecureField("一次性验证码（如已开启）", text: $otp)
                            .disabled(model.busy || model.reconnecting || model.pairingStatus != nil)
                            .keyboardType(.numberPad)
                        Button {
                            Task { await model.connect(password: password, otp: otp) }
                        } label: {
                            if model.busy || model.reconnecting { ProgressView() } else { Text("连接 NAS") }
                        }
                        .disabled(model.busy || model.reconnecting || model.settings.peer.isEmpty || model.settings.serverName.isEmpty || model.settings.root.isEmpty || model.settings.account.isEmpty || password.isEmpty)
                    }
                }
            }
            .navigationTitle("BinDrive")
            .onAppear {
                if password.isEmpty { password = CredentialStore.read(model.settings.credentialKey) }
            }
            .sheet(isPresented: $showingOffline) { OfflineView() }
            .sheet(isPresented: $scanning) {
                NavigationStack {
                    QRScannerView { code in
                        scanning = false
                        if ReviewDemoCode.matches(code) {
                            model.enterDemo()
                        } else if let invitation = PairingInvitation.parse(code) {
                            model.pairingStatus = "正在安全领取 Mac 设置…"
                            Task {
                                do {
                                    let pairing = try await MobilePairingClient.retrieve(invitation)
                                    await model.applyPairing(pairing)
                                } catch {
                                    model.pairingStatus = nil
                                    model.error = error.localizedDescription
                                }
                            }
                        } else if let pairing = MobilePairing.parse(code) {
                            // Older Mac builds displayed credentials directly in the QR.
                            Task { await model.applyPairing(pairing) }
                        } else {
                            model.error = "不是有效的 BinDrive 配对二维码，或配对码已过期"
                        }
                    }
                    .ignoresSafeArea()
                    .navigationTitle("扫配对二维码")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { scanning = false }
                        }
                    }
                }
            }
        }
    }
}
