import Observation
import SwiftUI

/// A paid Mac App Store purchase grants access to this app. Website activation
/// codes and external checkout are intentionally absent from the store target.
@MainActor
@Observable
final class LicenseModel {
    let hasAccess = true
    let compactLabel = "App Store 已购买"
    var onAccessChange: ((Bool) -> Void)?

    func start() { onAccessChange?(true) }
    func stop() {}
}

struct LicenseView: View {
    @Environment(\.dismiss) private var dismiss
    let model: LicenseModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("BinDrive · App Store 版", systemImage: "checkmark.seal.fill")
                    .font(.headline).foregroundStyle(.blue)
                Spacer()
                Button("完成") { dismiss() }
            }
            Text("通过 App Store 购买后，可在支持的平台使用。更新由 App Store 提供。")
                .font(.callout)
        }
        .padding(20)
        .frame(width: 430)
    }
}
