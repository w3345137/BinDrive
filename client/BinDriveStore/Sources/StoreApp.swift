import AppKit
import BinDriveCore
import SwiftUI

@main
struct BinDriveStoreApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("BinDrive") {
            StoreContentView(model: model)
        }
        .defaultSize(width: 500, height: 400)
        .windowResizability(.contentSize)
    }
}

private struct StoreContentView: View {
    @Bindable var model: AppModel
    @State private var onboarding = NASOnboardingModel()
    @State private var editing = false
    @State private var pairing = false
    @State private var showingDemo = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: model.menuBarSymbol)
                        .font(.title).foregroundStyle(.indigo)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("BinDrive · NAS").font(.headline)
                        Text(model.nasConnectionMessage)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.hasStoredNASConfiguration {
                        Button("打开文件夹", systemImage: "folder") { model.openNASFolder() }
                            .buttonStyle(.borderedProminent)
                    }
                }

                if !model.hasStoredNASConfiguration || editing {
                    Button("查看离线演示", systemImage: "play.rectangle") { showingDemo = true }
                        .buttonStyle(.bordered)
                    NASOnboardingCard(model: onboarding,
                                      showsCloseButton: model.hasStoredNASConfiguration,
                                      onDismiss: { editing = false })
                } else {
                    statusCard
                    actions
                    if !model.nasDownloadTransfers.isEmpty || !model.nasUploadTransfers.isEmpty {
                        activityCard
                    }
                }

                if let error = model.syncFolderOpenError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                HStack {
                    Text("Mac App Store 版 · 通过 App Store 更新")
                        .font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button("退出") { model.quit() }.buttonStyle(.plain)
                }
            }
            .padding(16)
        }
        .frame(width: 470, height: model.hasStoredNASConfiguration ? 510 : 350)
        .onAppear(perform: configureOnboarding)
        .sheet(isPresented: $showingDemo) { StoreDemoView() }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(model.dashboardSyncStatus.title, systemImage: model.menuBarSymbol)
                .font(.subheadline.weight(.semibold))
            Text(model.dashboardSyncStatus.detail)
            Text(model.tailscaleConnectionMessage)
            Text("本地已下载：\(model.localDownloadedFileCount.formatted()) 个文件 · " +
                 ByteCountFormatter.string(fromByteCount: model.localDownloadedBytes, countStyle: .file))
            if let message = model.availabilityActionMessage { Text(message).foregroundStyle(.orange) }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button(model.isPaused ? "继续同步" : "暂停同步",
                   systemImage: model.isPaused ? "play.circle" : "pause.circle") {
                model.togglePause()
            }
            Button("连接设置", systemImage: "gearshape") {
                onboarding.loadExistingConfiguration()
                editing = true
            }
            Button("手机配对", systemImage: "qrcode") { pairing = true }
                .popover(isPresented: $pairing) { MobilePairingQRView() }
            Button("离线演示", systemImage: "play.rectangle") { showingDemo = true }
            Spacer()
        }
        .controlSize(.small)
    }

    private var activityCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("最近传输").font(.subheadline.weight(.semibold))
            ForEach(Array((model.nasDownloadTransfers + model.nasUploadTransfers).prefix(5)), id: \.id) { item in
                HStack {
                    Image(systemName: item.direction == .download ? "arrow.down" : "arrow.up")
                    Text(item.relativePath).lineLimit(1)
                    Spacer()
                    Text(item.status.rawValue).foregroundStyle(.secondary)
                }
                .font(.caption)
            }
        }
        .padding(12)
        .background(.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }

    private func configureOnboarding() {
        onboarding.onSaved = {
            editing = false
            model.reloadNASConfiguration()
        }
        onboarding.onPrepareSave = { try await model.prepareNASConfigurationChange() }
        onboarding.onApplyRemoteAccess = { enabled, target in
            model.setRemoteAccessEnabled(enabled)
            if !target.isEmpty { _ = model.saveTailscaleTarget(target) }
        }
    }
}
