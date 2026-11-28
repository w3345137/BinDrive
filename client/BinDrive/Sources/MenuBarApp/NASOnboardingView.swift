import AppKit
import SwiftUI

/// First-run / edit NAS connection card shown on the NAS tab (A1).
/// Flow: form → (certificate TOFU confirm) → share picker → save & reconnect.
struct NASOnboardingCard: View {
    @Bindable var model: NASOnboardingModel
    /// Edit mode (opened from the gear button) shows a close button; first-run
    /// setup has nothing to fall back to, so it stays open.
    var showsCloseButton: Bool
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "externaldrive.badge.plus")
                    .foregroundStyle(.indigo)
                Text(model.isEditingExisting ? "修改 NAS 连接" : "连接你的 NAS")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if showsCloseButton {
                    Button { onDismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("关闭")
                }
            }

            switch model.phase {
            case .editing, .testing, .failed:
                formContent
            case let .trustRequired(fingerprint, endpoint, isRotation):
                trustContent(fingerprint: fingerprint, endpoint: endpoint, isRotation: isRotation)
            case let .otpRequired(message):
                VStack(alignment: .leading, spacing: 8) {
                    Label("两步验证", systemImage: "lock.shield")
                        .font(.subheadline.weight(.semibold))
                    Text(message).font(.caption).foregroundStyle(.secondary)
                    SecureField("一次性验证码", text: $model.otpCode)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { model.submitOTP() }
                    Text("验证后会将这台 Mac 记为受信任设备，以便后台同步。设备授权仅保存在系统钥匙串，可在 DSM 中撤销；验证码不会保存。")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("返回") { model.retry() }.controlSize(.small)
                        Spacer()
                        Button("验证并记住这台 Mac") { model.submitOTP() }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                            .disabled(model.otpCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            case let .choosingShare(shares):
                shareContent(shares)
            case .saving:
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text("正在保存并连接…").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 8)
            }
        }
        .padding(10)
        .background(.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Form

    @ViewBuilder private var formContent: some View {
        if case let .failed(message) = model.phase {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        fieldRow("服务器") {
            TextField("192.168.1.5 或 nas.example.com:5001", text: $model.address)
        }
        Text("支持群晖 DSM 7。地址在 DSM「控制面板 › 网络 › 网络界面」查看，需启用 HTTPS（默认端口 5001）。")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        fieldRow("账号") {
            TextField("DSM 用户名", text: $model.account)
        }
        fieldRow("密码") {
            SecureField("DSM 密码", text: $model.password)
        }
        Divider()
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text("外网访问（可选）").font(.caption.weight(.semibold))
                Text(model.remoteAccessEnabled
                     ? "通过 Tailscale 加密组网，离开局域网也能连接 NAS"
                     : "不开启，仅局域网内使用")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("外网访问", isOn: $model.remoteAccessEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        if model.remoteAccessEnabled {
            fieldRow("地址") {
                TextField("NAS 的 Tailscale 地址，如 100.x.x.x:5001", text: $model.tailscaleTarget)
            }
            HStack {
                Text("需先在 NAS 上安装 Tailscale 套件并登录账号，地址可稍后再填。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("查看教程") {
                    NSWorkspace.shared.open(URL(string: "https://tailscale.com/kb/1131/synology/")!)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            if !model.remoteAccessSectionIsValid {
                Text("格式应为「主机:端口」，例如 100.64.0.1:5001")
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        HStack {
            Text("密码只存入系统钥匙串，指纹校验防止连到伪装服务器。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer()
            if model.phase == .testing {
                ProgressView().controlSize(.small)
            }
            Button("测试连接") { model.testConnection() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!model.canTest)
        }
    }

    private func fieldRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
            content()
                .textFieldStyle(.roundedBorder)
                .font(.caption)
        }
    }

    // MARK: - Certificate TOFU

    private func trustContent(fingerprint: String, endpoint: String, isRotation: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(isRotation ? "服务器证书已变更" : "首次连接，请核对证书指纹",
                  systemImage: isRotation ? "exclamationmark.shield.fill" : "shield.lefthalf.filled")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isRotation ? .orange : .indigo)
            Text(isRotation
                 ? "\(endpoint) 出示了和之前不同的证书。证书会定期轮换；如果最近没有更换过 NAS 或网络环境，请先确认没有异常再信任。"
                 : "请确认 \(endpoint) 的证书指纹与 DSM「控制面板 › 安全性 › 证书」中显示的一致。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(NASOnboardingModel.formattedFingerprint(fingerprint))
                .font(.caption.monospaced())
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .center)
                .background(.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Button("取消") { model.cancelTrust() }
                    .controlSize(.small)
                Spacer()
                Button("信任并继续") { model.confirmTrust() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
    }

    // MARK: - Share picker

    private func shareContent(_ shares: [String]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("连接成功，选择要管理的共享文件夹", systemImage: "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.green)
            HStack(spacing: 8) {
                Text("文件夹")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
                Picker("共享文件夹", selection: $model.selectedShare) {
                    ForEach(shares, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            .onChange(of: model.selectedShare) { _, _ in model.shareSelectionChanged() }
            HStack(spacing: 8) {
                Text("同步范围")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
                Picker("同步范围", selection: $model.selectedSubfolder) {
                    Text("整个共享文件夹").tag("")
                    ForEach(model.availableSubfolders, id: \.self) { Text("仅「\($0)」").tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                if model.loadingSubfolders {
                    ProgressView().controlSize(.small)
                }
            }
            if let error = model.subfolderLoadError {
                HStack(alignment: .top, spacing: 6) {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("重试") { model.retrySubfolderLoad() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
            }
            if model.syncScopeWillRebuild {
                Label("更改同步范围会重建本地文件视图。已下载文件可能重新下载；未上传的本地改动由系统保全，BinDrive 会显示恢复位置。", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("BinDrive 会把它挂载到访达侧边栏，文件按需下载。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("保存并连接") { model.saveSelection() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(model.loadingSubfolders || model.selectedShare.isEmpty || !model.remoteAccessSectionIsValid)
            }
        }
    }
}
