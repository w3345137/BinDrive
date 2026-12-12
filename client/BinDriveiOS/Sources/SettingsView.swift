import SwiftUI

/// 设置：当前连接信息、版本与重新配置入口。
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var confirmReset = false
    @State private var password = ""
    @State private var otp = ""

    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short) (\(build))"
    }

    private enum ProductLinks {
        static let website = URL(string: "https://github.com/w3345137/BinDrive")!
        static let support = URL(string: "https://github.com/w3345137/BinDrive/issues")!
        static let privacy = URL(string: "https://github.com/w3345137/BinDrive")!
        static let terms = URL(string: "https://github.com/w3345137/BinDrive/blob/main/LICENSE")!
    }

    var body: some View {
        Form {
                Section("连接") {
                    LabeledContent("NAS 地址", value: model.settings.peer)
                    LabeledContent("共享目录", value: model.settings.root)
                    LabeledContent(model.managedMode ? "设备" : "账号", value: model.settings.account)
                    LabeledContent("组网", value: model.network)
                    LabeledContent("NAS", value: model.connectionStatus)
                    Button {
                        Task { await model.reconnect() }
                    } label: {
                        if model.busy || model.reconnecting { ProgressView() } else { Label("重新连接", systemImage: "arrow.clockwise") }
                    }
                    .disabled(model.busy || model.reconnecting || model.downloading != nil)
                    if !model.managedMode {
                        DisclosureGroup("重新认证") {
                            SecureField("新密码（留空使用已保存密码）", text: $password)
                            SecureField("一次性验证码（如已开启）", text: $otp).keyboardType(.numberPad)
                            Button("验证并连接") {
                                Task {
                                    await model.connect(password: password.isEmpty ? CredentialStore.read(model.settings.credentialKey) : password, otp: otp)
                                    password = ""; otp = ""
                                }
                            }.disabled(model.busy || model.reconnecting || model.downloading != nil)
                            if let url = model.authURL { Link("完成 Tailscale 授权", destination: url) }
                        }
                    }
                }
                Section("存储") {
                    LabeledContent("已下载", value: "\(model.visibleOffline.count) 个文件")
                    LabeledContent("占用空间", value: ByteCountFormatter.string(
                        fromByteCount: model.offline.reduce(0) { $0 + $1.size }, countStyle: .file))
                }
                if !model.managedMode {
                    Section {
                        Button("断开并重新配置", role: .destructive) { confirmReset = true }
                            .disabled(model.busy || model.downloading != nil)
                            .confirmationDialog("断开后需要重新扫描 Mac 配对码，或手动输入 NAS 设置", isPresented: $confirmReset, titleVisibility: .visible) {
                                Button("断开连接", role: .destructive) { model.disconnect() }
                                Button("取消", role: .cancel) {}
                            }
                    }
                }
                Section("连接诊断") {
                    Button("生成连接诊断") { Task { await model.exportDiagnostics() } }
                    if let url = model.diagnosticsURL {
                        ShareLink(item: url) { Label("导出连接诊断", systemImage: "square.and.arrow.up") }
                    }
                    Text("仅包含连接阶段、耗时和错误类别，不包含账号、密码、文件名或服务器地址。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("关于") {
                    LabeledContent("版本", value: version)
                    Link(destination: ProductLinks.website) {
                        Label("BinDrive 官网", systemImage: "safari")
                    }
                    Link(destination: ProductLinks.support) {
                        Label("使用帮助", systemImage: "questionmark.circle")
                    }
                    Link(destination: ProductLinks.privacy) {
                        Label("隐私说明", systemImage: "hand.raised")
                    }
                    Link(destination: ProductLinks.terms) {
                        Label("服务条款", systemImage: "doc.text")
                    }
                }
        }
        .navigationTitle("设置")
    }
}
