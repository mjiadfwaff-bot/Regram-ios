// MARK: Regram — MixLink nodes, config polling diagnostics, and QR commercial node import controller.
import Foundation
import SwiftUI
import UIKit
import AccountContext
import Display
import RGSwiftUI
import MixLinkConfigUI

public func mixLinkNodeSettingsController(context: AccountContext) -> ViewController {
    let data = context.sharedContext.currentPresentationData.with { $0 }
    let controller = LegacySwiftUIController(presentation: .navigation, theme: data.theme, strings: data.strings)
    controller.bindAppearance(context.sharedContext.presentationData)
    controller.title = "MixLink 节点与线路"

    let view = RGSwiftUIView(legacyController: controller, manageSafeArea: true) {
        MixLinkNodeCenterView(
            allowCrossClusterAutoSwitch: false,
            onOpenQRScanner: { [weak controller] onScan in
                let scanner = MixLinkQRScannerViewController(onScan: onScan)
                let nav = UINavigationController(rootViewController: scanner)
                nav.modalPresentationStyle = .fullScreen
                controller?.present(nav, animated: true)
            },
            onRequestPasteImport: { [weak controller] onImport in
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
                controller?.present(alert, animated: true)
            }
        )
    }

    controller.bind(controller: UIHostingController(rootView: view, ignoreSafeArea: true))
    return controller
}
