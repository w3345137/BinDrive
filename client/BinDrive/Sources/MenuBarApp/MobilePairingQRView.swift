import AppKit
import BinDriveAuth
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The visible code contains only a one-use rendezvous. NAS credentials are
/// sent after the phone connects, encrypted to the public key in the QR code.
struct MobilePairingQRView: View {
    @State private var manualAuthKey = ""
    @State private var invitation: PairingInvitation?
    @State private var pairingServer: MobilePairingServer?
    @State private var paired = false
    @State private var pairingError: String?
    @State private var authKeyPrepared = false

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
                    Text("此码不含手机组网授权；离开局域网可能需要单独接入远程组网。")
                        .font(.caption2).foregroundStyle(.orange)
                }
            } else if paired {
                Label("手机已领取设置，配对码已失效", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if let pairingError {
                Label(pairingError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Button("重新生成配对码") {
                    startPairing(authKey: manualAuthKey.trimmingCharacters(in: .whitespacesAndNewlines))
                }.font(.caption)
            } else {
                ProgressView("正在生成一次性配对码…")
            }

            SecureField("远程组网一次性授权密钥（可选）", text: $manualAuthKey)
                .textFieldStyle(.roundedBorder).font(.caption)
            if !manualAuthKey.isEmpty {
                Button("用此密钥重新生成配对码") {
                    startPairing(authKey: manualAuthKey.trimmingCharacters(in: .whitespacesAndNewlines))
                }.font(.caption)
            }
            Text("二维码不含 NAS 密码；领取设置后自动失效。")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 320)
        .onAppear {
            if invitation == nil && !paired {
                startPairing(authKey: manualAuthKey.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        .onDisappear { pairingServer?.stop(); pairingServer = nil }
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
