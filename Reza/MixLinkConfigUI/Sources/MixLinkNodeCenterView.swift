import SwiftUI
import UIKit
import MixLinkConfig
import RGAppGroupIdentifier

@MainActor
final class MixLinkNodeCenterViewModel: ObservableObject {
    @Published var snapshot: MixLinkActiveNodeSnapshot
    @Published var nodes: [MixLinkNodeConfig]
    @Published var probeResults: [String: MixLinkNodeProbeResult]
    @Published var endpointStatuses: [MixLinkEndpointStatus]
    @Published var configVersion: Int64
    @Published var lastFetchedAt: TimeInterval?
    @Published var isRefreshingConfig = false
    @Published var isProbing = false
    @Published var statusBanner: String?
    @Published var pendingRestartCluster: (from: String, to: String, nodeName: String)?

    private let manager: MixLinkConfigManager
    private let allowCrossClusterAutoSwitch: Bool
    private var observers: [NSObjectProtocol] = []

    init(manager: MixLinkConfigManager = .shared, allowCrossClusterAutoSwitch: Bool = false) {
        self.manager = manager
        self.allowCrossClusterAutoSwitch = allowCrossClusterAutoSwitch
        let st = manager.currentState
        self.snapshot = manager.activeSnapshot
        self.nodes = manager.allNodes
        self.probeResults = manager.currentProbeResults()
        self.endpointStatuses = manager.endpointStatuses
        self.configVersion = st.cachedPayload?.configVersion ?? 0
        self.lastFetchedAt = st.lastFetchedAt

        let c1 = NotificationCenter.default.addObserver(forName: .mixLinkConfigDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
        let c2 = NotificationCenter.default.addObserver(forName: .mixLinkProbeResultsDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
        self.observers = [c1, c2]
    }

    deinit {
        for obs in self.observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func reload() {
        let st = self.manager.currentState
        self.snapshot = self.manager.activeSnapshot
        self.nodes = self.manager.allNodes
        self.probeResults = self.manager.currentProbeResults()
        self.endpointStatuses = self.manager.endpointStatuses
        self.configVersion = st.cachedPayload?.configVersion ?? 0
        self.lastFetchedAt = st.lastFetchedAt
    }

    func clusterGroups() -> [(clusterId: String, title: String, hasSavedAccount: Bool, nodes: [MixLinkNodeConfig])] {
        var order: [String] = []
        var grouped: [String: [MixLinkNodeConfig]] = [:]
        for node in self.nodes {
            if grouped[node.clusterId] == nil {
                order.append(node.clusterId)
            }
            grouped[node.clusterId, default: []].append(node)
        }
        let appGroupPath = rgDataContainerURL()?.path
        return order.map { cid in
            let list = grouped[cid] ?? []
            let title: String
            if cid == MixLinkConfigDefaults.officialClusterId {
                title = "官方集群 (Official)"
            } else if let provider = list.compactMap({ $0.commercial?.providerName }).first {
                title = "\(provider) · \(cid)"
            } else {
                title = "自部署集群 · \(cid)"
            }
            let saved = appGroupPath.map { MixLinkConfigStore.hasExistingAccountData(appGroupPath: $0, clusterId: cid) } ?? false
            return (cid, title, saved, list)
        }
    }

    func selectAutoMode() {
        let result = self.manager.setAutoSelectionMode(allowCrossCluster: self.allowCrossClusterAutoSwitch)
        self.handleSwitchResult(result)
    }

    func selectNode(_ node: MixLinkNodeConfig) {
        let result = self.manager.selectNode(id: node.id)
        self.handleSwitchResult(result)
    }

    func deleteCustomNode(_ node: MixLinkNodeConfig) {
        guard node.source == .qrImported || node.source == .manual else { return }
        let result = self.manager.removeCustomNode(id: node.id)
        self.handleSwitchResult(result)
    }

    func probeAll() {
        self.isProbing = true
        self.manager.probeAllNodes(
            autoApplyIfInAutoMode: self.snapshot.selectionMode == .auto,
            allowCrossClusterAutoSwitch: self.allowCrossClusterAutoSwitch
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isProbing = false
                self?.reload()
            }
        }
    }

    func refreshConfig(force: Bool) {
        self.isRefreshingConfig = true
        self.statusBanner = nil
        self.manager.refreshConfig(forceIgnoreCooldown: force) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.isRefreshingConfig = false
                switch result {
                case let .success(info):
                    self.statusBanner = "已同步配置 v\(info.payload.configVersion)（来源：\(URL(string: info.succeededEndpoint)?.host ?? info.succeededEndpoint)）"
                case let .failure(err):
                    self.statusBanner = "配置同步失败：\(err.description)"
                }
                self.reload()
            }
        }
    }

    func handleImportString(_ raw: String) {
        let result = self.manager.importFromQRCodeOrURL(raw)
        switch result {
        case let .success(.importedNodes(imported)):
            self.statusBanner = "已导入 \(imported.count) 个节点：\(imported.map(\.name).joined(separator: "、"))"
            self.reload()
        case let .success(.addedSubscription(url)):
            self.statusBanner = "已添加订阅源 \(url)，正在后台拉取..."
            self.reload()
        case let .failure(err):
            self.statusBanner = "导入失败：\(err.description)"
        }
    }

    func confirmRestartNow() {
        self.manager.store.syncDefaultsSnapshot()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            exit(0)
        }
    }

    private func handleSwitchResult(_ result: MixLinkNodeSwitchResult) {
        self.reload()
        switch result {
        case .unchanged:
            break
        case let .appliedSameCluster(node):
            self.statusBanner = "已切换至「\(node.name)」（同集群内账号与聊天记录保持不变）"
        case let .requiresRestartForClusterChange(fromClusterId, toClusterId, node):
            self.pendingRestartCluster = (fromClusterId, toClusterId, node.name)
        }
    }
}

public struct MixLinkNodeCenterView: View {
    @StateObject private var vm: MixLinkNodeCenterViewModel
    private let onOpenQRScanner: (@escaping (String) -> Void) -> Void
    private let onRequestPasteImport: (@escaping (String) -> Void) -> Void

    public init(
        allowCrossClusterAutoSwitch: Bool = false,
        onOpenQRScanner: @escaping (@escaping (String) -> Void) -> Void,
        onRequestPasteImport: @escaping (@escaping (String) -> Void) -> Void
    ) {
        self._vm = StateObject(wrappedValue: MixLinkNodeCenterViewModel(allowCrossClusterAutoSwitch: allowCrossClusterAutoSwitch))
        self.onOpenQRScanner = onOpenQRScanner
        self.onRequestPasteImport = onRequestPasteImport
    }

    public var body: some View {
        List {
            if let banner = self.vm.statusBanner {
                Section {
                    Text(banner)
                        .font(.footnote)
                        .foregroundColor(.accentColor)
                }
            }

            Section(header: Text("当前线路")) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(self.vm.snapshot.node.name)
                            .font(.headline)
                        Text("集群：\(self.vm.snapshot.clusterId) · 模式：\(self.vm.snapshot.selectionMode == .auto ? "自动择优" : "手动指定")")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    self.latencyBadge(for: self.vm.snapshot.node.id)
                }

                Button {
                    self.vm.selectAutoMode()
                } label: {
                    HStack {
                        Text("自动择优 (Auto)")
                        Spacer()
                        if self.vm.snapshot.selectionMode == .auto {
                            Image(systemName: "checkmark")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }

            ForEach(self.vm.clusterGroups(), id: \.clusterId) { group in
                Section(header: HStack {
                    Text(group.title)
                    if group.hasSavedAccount {
                        Text("已保留账号")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.18))
                            .foregroundColor(.green)
                            .cornerRadius(4)
                    }
                }) {
                    ForEach(group.nodes) { node in
                        Button {
                            self.vm.selectNode(node)
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(node.name)
                                            .foregroundColor(.primary)
                                        if node.commercial?.recommended == true {
                                            Text("推荐")
                                                .font(.caption2)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.accentColor.opacity(0.16))
                                                .foregroundColor(.accentColor)
                                                .cornerRadius(4)
                                        }
                                        if node.source == .qrImported {
                                            Text("扫码导入")
                                                .font(.caption2)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.orange.opacity(0.16))
                                                .foregroundColor(.orange)
                                                .cornerRadius(4)
                                        }
                                    }
                                    if let ep = node.dcs.first {
                                        Text("\(ep.host):\(ep.port)")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    } else if node.type == .official {
                                        Text("Telegram 官方数据中心")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                }
                                Spacer()
                                self.latencyBadge(for: node.id)
                                if self.vm.snapshot.node.id == node.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.accentColor)
                                }
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            if node.source == .qrImported || node.source == .manual {
                                Button(role: .destructive) {
                                    self.vm.deleteCustomNode(node)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }

            Section(
                header: Text("商业节点与扫码导入"),
                footer: Text("支持扫描 mixlink://node 或 mixlink://config 二维码导入专属节点/订阅。每个集群使用独立数据空间，切换节点时各集群账号与记录均完整保留。")
            ) {
                Button {
                    self.onOpenQRScanner { scanned in
                        self.vm.handleImportString(scanned)
                    }
                } label: {
                    Label("扫码导入节点 / 订阅", systemImage: "qrcode.viewfinder")
                }

                Button {
                    self.onRequestPasteImport { raw in
                        self.vm.handleImportString(raw)
                    }
                } label: {
                    Label("粘贴节点链接 / JSON 导入", systemImage: "doc.on.clipboard")
                }

                if let storeUrlString = self.vm.snapshot.env.nodeStoreUrl, let url = URL(string: storeUrlString) {
                    Link(destination: url) {
                        Label("获取 MixLink 专属节点", systemImage: "globe")
                    }
                }
            }

            Section(
                header: Text("配置源轮询与冷却状态"),
                footer: Text("远程 /config 强制校验 Ed25519 签名；失效源自动冷却，上次成功源下次优先尝试。")
            ) {
                HStack {
                    Text("配置版本")
                    Spacer()
                    Text(self.vm.configVersion > 0 ? "v\(self.vm.configVersion)" : "内置默认（官方）")
                        .foregroundColor(.secondary)
                }

                ForEach(self.vm.endpointStatuses) { ep in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(ep.url)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            if ep.isLastSucceeded {
                                Text("优先源")
                                    .font(.caption2)
                                    .foregroundColor(.green)
                            } else if ep.isCoolingDown {
                                Text("冷却 \(self.formatCooldown(ep.cooldownRemainingSeconds))")
                                    .font(.caption2)
                                    .foregroundColor(.orange)
                            }
                        }
                        if let err = ep.lastError {
                            Text(err)
                                .font(.caption2)
                                .foregroundColor(.red)
                                .lineLimit(2)
                        }
                    }
                }

                Button {
                    self.vm.probeAll()
                } label: {
                    HStack {
                        Label("测试全部节点延迟", systemImage: "speedometer")
                        Spacer()
                        if self.vm.isProbing {
                            ProgressView()
                        }
                    }
                }
                .disabled(self.vm.isProbing)

                Button {
                    self.vm.refreshConfig(force: true)
                } label: {
                    HStack {
                        Label("强制刷新配置源（忽略冷却）", systemImage: "arrow.clockwise")
                        Spacer()
                        if self.vm.isRefreshingConfig {
                            ProgressView()
                        }
                    }
                }
                .disabled(self.vm.isRefreshingConfig)
            }
        }
        .listStyle(.insetGrouped)
        .onAppear {
            self.vm.reload()
            if self.vm.probeResults.isEmpty {
                self.vm.probeAll()
            }
        }
        .alert(
            "切换节点集群需要重启",
            isPresented: Binding(
                get: { self.vm.pendingRestartCluster != nil },
                set: { if !$0 { self.vm.pendingRestartCluster = nil } }
            )
        ) {
            Button("立即重启切换", role: .destructive) {
                self.vm.confirmRestartNow()
            }
            Button("稍后手动重启", role: .cancel) {
                self.vm.pendingRestartCluster = nil
            }
        } message: {
            if let info = self.vm.pendingRestartCluster {
                Text("已将活跃节点切换至「\(info.nodeName)」（\(info.from) → \(info.to)）。重启后生效，原有节点集群的账号与聊天记录已完整保留。")
            }
        }
    }

    @ViewBuilder
    private func latencyBadge(for nodeId: String) -> some View {
        if let result = self.vm.probeResults[nodeId] {
            if result.reachable, let ms = result.latencyMs {
                let color: Color = ms < 120 ? .green : (ms < 350 ? .orange : .red)
                Text("\(Int(ms.rounded())) ms")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(color)
            } else {
                Text("不可达")
                    .font(.caption)
                    .foregroundColor(.red)
            }
        } else {
            Text("--")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private func formatCooldown(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(1, Int((seconds / 60.0).rounded(.up)))
        let hours = totalMinutes / 60
        let mins = totalMinutes % 60
        if hours > 0 {
            return "\(hours)h\(mins)m"
        }
        return "\(mins)m"
    }
}

/// Modal UIKit entry point usable from pre-login screens (`AuthorizationUI`) or anywhere in UIKit.
public final class MixLinkNodeCenterViewController: UINavigationController {
    public static func makeModal(allowCrossClusterAutoSwitch: Bool = false) -> MixLinkNodeCenterViewController {
        let hostContainer = MixLinkNodeCenterHostController(allowCrossClusterAutoSwitch: allowCrossClusterAutoSwitch)
        let nav = MixLinkNodeCenterViewController(rootViewController: hostContainer)
        nav.modalPresentationStyle = .formSheet
        return nav
    }
}

public final class MixLinkNodeCenterHostController: UIViewController {
    private let allowCrossClusterAutoSwitch: Bool

    public init(allowCrossClusterAutoSwitch: Bool = false) {
        self.allowCrossClusterAutoSwitch = allowCrossClusterAutoSwitch
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        self.title = "MixLink 节点与线路"
        self.navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done,
            target: self,
            action: #selector(self.closeTapped)
        )

        let rootView = MixLinkNodeCenterView(
            allowCrossClusterAutoSwitch: self.allowCrossClusterAutoSwitch,
            onOpenQRScanner: { [weak self] onScan in
                self?.presentQRScanner(onScan: onScan)
            },
            onRequestPasteImport: { [weak self] onImport in
                self?.presentPastePrompt(onImport: onImport)
            }
        )
        let hosting = UIHostingController(rootView: rootView)
        self.addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        self.view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: self.view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: self.view.bottomAnchor),
        ])
        hosting.didMove(toParent: self)
    }

    @objc private func closeTapped() {
        self.dismiss(animated: true)
    }

    private func presentQRScanner(onScan: @escaping (String) -> Void) {
        let scanner = MixLinkQRScannerViewController(onScan: onScan)
        let nav = UINavigationController(rootViewController: scanner)
        nav.modalPresentationStyle = .fullScreen
        self.present(nav, animated: true)
    }

    private func presentPastePrompt(onImport: @escaping (String) -> Void) {
        let alert = UIAlertController(
            title: "导入节点链接或 JSON",
            message: "支持 mixlink://node?...、mixlink://config?url=... 或签名配置 JSON。",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.placeholder = "mixlink://node?..."
            tf.text = UIPasteboard.general.string
            tf.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "导入", style: .default, handler: { _ in
            if let text = alert.textFields?.first?.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onImport(text)
            }
        }))
        self.present(alert, animated: true)
    }
}
