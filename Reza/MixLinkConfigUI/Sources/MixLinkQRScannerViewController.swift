import UIKit
import AVFoundation

/// Lightweight native QR scanner for importing MixLink commercial nodes (`mixlink://node?...`)
/// and signed `/config` subscriptions (`mixlink://config?url=...`).
public final class MixLinkQRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    private let onScan: (String) -> Void
    private var captureSession: AVCaptureSession?
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didDeliverResult = false

    private let hintLabel: UILabel = {
        let label = UILabel()
        label.text = "对准 MixLink 节点或订阅二维码"
        label.textColor = .white
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.textAlignment = .center
        label.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        label.layer.cornerRadius = 10
        label.clipsToBounds = true
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    public init(onScan: @escaping (String) -> Void) {
        self.onScan = onScan
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        self.view.backgroundColor = .black
        self.title = "扫码导入节点"
        self.navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .cancel,
            target: self,
            action: #selector(self.cancelTapped)
        )

        self.view.addSubview(self.hintLabel)
        NSLayoutConstraint.activate([
            self.hintLabel.centerXAnchor.constraint(equalTo: self.view.centerXAnchor),
            self.hintLabel.bottomAnchor.constraint(equalTo: self.view.safeAreaLayoutGuide.bottomAnchor, constant: -36),
            self.hintLabel.widthAnchor.constraint(lessThanOrEqualTo: self.view.widthAnchor, constant: -40),
            self.hintLabel.heightAnchor.constraint(equalToConstant: 36),
        ])

        self.checkCameraAndStart()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        self.previewLayer?.frame = self.view.bounds
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        self.stopSession()
    }

    @objc private func cancelTapped() {
        self.stopSession()
        self.dismiss(animated: true)
    }

    private func checkCameraAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            self.setupCaptureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.setupCaptureSession()
                    } else {
                        self.showUnavailable(message: "未获得相机权限，请在系统设置中开启相机权限，或使用「粘贴链接导入」。")
                    }
                }
            }
        default:
            self.showUnavailable(message: "未获得相机权限，请在系统设置中开启相机权限，或使用「粘贴链接导入」。")
        }
    }

    private func setupCaptureSession() {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else {
            self.showUnavailable(message: "当前设备无可用相机（如模拟器），请使用「粘贴链接 / JSON 导入」。")
            return
        }

        let session = AVCaptureSession()
        guard session.canAddInput(input) else {
            self.showUnavailable(message: "无法初始化相机输入。")
            return
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            self.showUnavailable(message: "无法初始化二维码识别模块。")
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
        output.metadataObjectTypes = [.qr]

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = self.view.bounds
        self.view.layer.insertSublayer(preview, at: 0)

        self.previewLayer = preview
        self.captureSession = session
        DispatchQueue.global(qos: .userInitiated).async {
            session.startRunning()
        }
    }

    private func stopSession() {
        guard let session = self.captureSession, session.isRunning else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            session.stopRunning()
        }
    }

    private func showUnavailable(message: String) {
        let alert = UIAlertController(title: "无法打开扫码", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default, handler: { [weak self] _ in
            self?.dismiss(animated: true)
        }))
        self.present(alert, animated: true)
    }

    public func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !self.didDeliverResult,
              let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let raw = obj.stringValue,
              !raw.isEmpty else {
            return
        }
        self.didDeliverResult = true
        self.stopSession()
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
        self.dismiss(animated: true) { [onScan = self.onScan] in
            onScan(raw)
        }
    }
}
