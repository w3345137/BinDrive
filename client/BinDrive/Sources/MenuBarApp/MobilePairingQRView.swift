import AppKit
import BinDriveAuth
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The visible code contains only a one-use rendezvous. NAS credentials are
/// sent after the phone connects, encrypted to the public key in the QR code.
struct MobilePairingQRView: View {
    @State private var manualAuthKey = ""
    @State private var clientID = ""
    @State private var clientSecret = ""
    @State private var deviceTag = "tag:bindrive-mobile"
    @State private var oauthLoaded = false
    @State private var minting = false
    @State private var mintError: String?
    @State private var invitation: PairingInvitation?
    @State private var pairingServer: MobilePairingServer?
    @State private var paired = false
    @State private var pairingError: String?
    @State private var authKeyPrepared = false

    private var oauthConfigured: Bool { !clientID.isEmpty && !clientSecret.isEmpty }
    private var qrText: String? {
        guard let invitation, let data = try? JSONEncoder().encode(invitation) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    var body: some View {
        VStack(spacing: 10) {
            if let text = qrText, let image = Self.qrImage(text) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 216, height: 216)
                    .padding(10)
                    .background(.white, in: RoundedRectangle(cornerRadius: 8))
                Text(authKeyPrepared ? "手机扫码后可独立访问 NAS" : "仅局域网配对码")
                    .font(.caption)
                Text("一次性配对码 · 2 分钟有效 · 手机与 Mac 需在同一 Wi-Fi")
                    .font(.caption2).foregroundStyle(.secondary)
                if !authKeyPrepared {
                    Text("此码不含手机组网授权；离开局域网可能需要单独登录 Tailscale。")
                        .font(.caption2).foregroundStyle(.orange)
                }
            } else if paired {
                Label("手机已领取设置，配对码已失效", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if minting {
                ProgressView("正在准备手机组网授权…")
            } else if let mintError {
                Label("手机组网授权失败", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text(mintError).font(.caption2).foregroundStyle(.secondary)
                Button("重试组网授权") { mintIfPossible() }.font(.caption)
                Button("仅在局域网配对") { startPairing(authKey: "") }.font(.caption)
            } else if let pairingError {
                Label(pairingError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Button("重新生成配对码") {
                    if oauthConfigured { mintIfPossible() }
                    else { startPairing(authKey: manualAuthKey) }
                }.font(.caption)
            } else if !oauthConfigured {
                Label("先完成一次手机组网授权设置", systemImage: "iphone.gen3.radiowaves.left.and.right")
                    .font(.subheadline)
                Text("配置后，新手机只需在同一 Wi-Fi 扫码；配对完成后手机可独立使用，Mac 无需保持在线。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("仅在局域网配对") { startPairing(authKey: "") }
                    .font(.caption)
            } else {
                ProgressView("正在生成一次性配对码…")
            }

            if !oauthConfigured {
                SecureField("Tailscale 一次性授权密钥（可选）", text: $manualAuthKey)
                    .textFieldStyle(.roundedBorder).font(.caption)
                if !manualAuthKey.isEmpty {
                    Button("用此密钥重新生成配对码") {
                        startPairing(authKey: manualAuthKey.trimmingCharacters(in: .whitespacesAndNewlines))
                    }.font(.caption)
                }
            }
            DisclosureGroup(oauthConfigured ? "管理手机组网授权" : "首次设置手机免登录组网") {
                VStack(alignment: .leading, spacing: 6) {
                    SecureField("OAuth Client ID", text: $clientID)
                        .textFieldStyle(.roundedBorder).font(.caption)
                    SecureField("OAuth Client Secret", text: $clientSecret)
                        .textFieldStyle(.roundedBorder).font(.caption)
                    TextField("手机设备标签", text: $deviceTag)
                        .textFieldStyle(.roundedBorder).font(.caption)
                    Button("保存并准备组网授权") { saveOAuth() }.font(.caption)
                    Text("首次在 Tailscale 管理后台创建可签发手机授权的 OAuth 客户端，并允许手机标签访问 NAS。以后配对新手机无需重复设置。")
                        .font(.caption2).foregroundStyle(.secondary)
                }.padding(.top, 4)
            }.font(.caption2)
            Text("二维码不含 NAS 密码；领取设置后自动失效。")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 320)
        .onAppear {
            guard !oauthLoaded else { return }
            oauthLoaded = true
            if let oauth = SharedNASConfigurationStore.loadTailscaleOAuth() {
                clientID = oauth.clientID
                clientSecret = oauth.clientSecret
                deviceTag = oauth.tag
            }
            if oauthConfigured { mintIfPossible() }
        }
        .onDisappear { pairingServer?.stop(); pairingServer = nil }
    }

    private func saveOAuth() {
        do {
            try SharedNASConfigurationStore.saveTailscaleOAuth(
                clientID: clientID, clientSecret: clientSecret, tag: deviceTag)
            mintIfPossible()
        } catch { mintError = error.localizedDescription }
    }

    private func mintIfPossible() {
        guard oauthConfigured, !minting else { return }
        pairingServer?.stop(); pairingServer = nil; invitation = nil
        minting = true; mintError = nil
        let id = clientID, secret = clientSecret, tag = deviceTag
        Task {
            do {
                let key = try await TailscaleAuthKeyMinter.shared.mintKey(
                    clientID: id, clientSecret: secret, tag: tag)
                await MainActor.run { minting = false; startPairing(authKey: key) }
            } catch {
                await MainActor.run { mintError = error.localizedDescription; minting = false }
            }
        }
    }

    private func startPairing(authKey: String) {
        authKeyPrepared = !authKey.isEmpty
        pairingServer?.stop(); invitation = nil; paired = false; pairingError = nil
        guard SharedNASConfigurationStore.mobilePairingPayload() != nil else {
            pairingError = "请先在 Mac 上保存 NAS 连接和密码"
            return
        }
        let server = MobilePairingServer(authKey: authKey) {
            Task { @MainActor in paired = true; invitation = nil }
        }
        pairingServer = server
        server.start { result in
            Task { @MainActor in
                switch result {
                case .success(let code):
                    invitation = code
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(120))
                        if invitation?.ticket == code.ticket {
                            invitation = nil
                            pairingError = "配对码已过期"
                        }
                    }
                case .failure(let error): pairingError = error.localizedDescription
                }
            }
        }
    }

    private static func qrImage(_ string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scale = 216 / output.extent.width
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let representation = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: representation.size)
        image.addRepresentation(representation)
        return image
    }
}
