import BinDriveCore
import SwiftUI

struct LicenseView: View {
    @Bindable var model: LicenseModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("BinDrive 开源版", systemImage: "checkmark.seal")
                    .font(.headline)
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(.plain)
            }
            Text("完整功能免费开源，基于 MIT License 发布，无试用期限，无需授权码。")
                .font(.callout)
            Text("第三方开源组件遵循各自的许可证，详情见应用资源中的 ThirdPartyNotices.txt。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Link("项目主页与使用帮助", destination: URL(string: "https://github.com/w3345137/BinDrive")!)
                .font(.caption)
        }
        .padding(20)
        .frame(width: 420)
    }
}
