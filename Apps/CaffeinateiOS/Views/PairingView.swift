import AVFoundation
import SwiftUI
import UIKit
import CaffeinateCore

/// Modal sheet for pairing a new Mac via native camera QR scanning or pasting a `caffeinate://pair?...` URI.
struct PairingView: View {
    @Bindable var store: RemoteStore
    @Environment(\.dismiss) private var dismiss

    enum PairingTab: String, CaseIterable, Identifiable {
        case scan
        case manual
        var displayName: String {
            switch self {
            case .scan: return String(localized: "Scan Code")
            case .manual: return String(localized: "Paste Code")
            }
        }

        var id: String { rawValue }
    }

    @State private var selectedTab: PairingTab = .scan
    @State private var manualCode: String = ""
    @State private var overrideHost: String = ""
    @State private var overridePort: String = ""
    @State private var isPairing: Bool = false
    @State private var localError: String? = nil

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker(String(localized: "Pairing Method"), selection: $selectedTab) {
                    ForEach(PairingTab.allCases) { tab in
                        Text(tab.displayName).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding()

                if let err = localError ?? store.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(CaffeinateTheme.lockCrimson)
                        Text(err)
                            .font(.caption)
                        Spacer()
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                }

                switch selectedTab {
                case .scan:
                    scannerContent
                case .manual:
                    manualContent
                }
            }
            .navigationTitle(String(localized: "Pair Mac (E2EE)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Close")) { dismiss() }
                }
            }
        }
    }

    private var scannerContent: some View {
        VStack(spacing: 16) {
            ZStack {
                QRCodeScannerView(diagnostics: store.diagnostics) { code in
                    guard !isPairing else { return }
                    Task { await executePairing(code: code) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(CaffeinateTheme.shieldIndigo.opacity(0.6), lineWidth: 2)
                )

                if isPairing {
                    ProgressView(String(localized: "Pairing securely…"))
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 320)
            .padding(.horizontal)

            Text(String(localized: "Scan the QR code in the Caffeinate dashboard on your Mac to pair securely."))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Spacer()
        }
    }

    private var manualContent: some View {
        Form {
            Section(String(localized: "Pairing Code (caffeinate://pair?...)")) {
                TextField(String(localized: "Paste the code from your Mac"), text: $manualCode, axis: .vertical)
                    .accessibilityIdentifier("pairing.code")
                    .lineLimit(3...6)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Button {
                    if let clip = UIPasteboard.general.string {
                        manualCode = clip
                    }
                } label: {
                    Label(String(localized: "Paste from Clipboard"), systemImage: "doc.on.clipboard")
                }
            }

            Section {
                TextField(String(localized: "Local IP address (optional)"), text: $overrideHost)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField(String(localized: "Port (optional)"), text: $overridePort)
                    .keyboardType(.numberPad)
            } header: {
                Text(String(localized: "Direct Connection (Optional)"))
            } footer: {
                Text(String(localized: "Leave these fields blank on the same Wi-Fi network. For another subnet or Tailscale, enter your Mac’s IP address and port."))
            }

            Section {
                Button {
                    Task {
                        let port = overridePort.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !port.isEmpty && (overrideHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                             || (UInt16(port) ?? 0) == 0) {
                            store.diagnostics.record(.pairing, .failed, route: .privateNetwork, reason: .invalidAddress)
                            localError = RemoteRouteError.privateAddress.localizedDescription
                            return
                        }
                        await executePairing(code: manualCode, host: overrideHost, port: UInt16(port))
                    }
                } label: {
                    HStack {
                        Spacer()
                        if isPairing {
                            ProgressView()
                        } else {
                            Text(String(localized: "Pair Securely"))
                                .font(.body.weight(.semibold))
                        }
                        Spacer()
                    }
                }
                .disabled(isPairing || manualCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("pairing.submit")
            }
        }
    }

    private func executePairing(code: String, host: String? = nil, port: UInt16? = nil) async {
        isPairing = true
        localError = nil
        let ok = await store.pair(rawCode: code, overrideHost: host, overridePort: port)
        isPairing = false
        if ok {
            dismiss()
        } else {
            localError = store.errorMessage ?? String(localized: "Couldn’t pair. Try again.")
        }
    }
}

// MARK: - Native AVFoundation QR Scanner

/// Only fills the selected Mac's secure entry field. The parent handles Save.
struct RelayCodeScannerView: View {
    let diagnostics: PhoneDiagnostics
    let onCodeScanned: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            QRCodeScannerView(diagnostics: diagnostics,
                              fallback: String(localized: "Camera unavailable. Close the scanner and paste the relay setup code."),
                              onCodeScanned: onCodeScanned)
                .navigationTitle(String(localized: "Scan Relay Code"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "Close")) { dismiss() }
                    }
                }
        }
    }
}

private struct QRCodeScannerView: UIViewControllerRepresentable {
    let diagnostics: PhoneDiagnostics
    var fallback: String? = nil
    let onCodeScanned: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.diagnostics = diagnostics
        vc.fallback = fallback
        vc.onCodeScanned = onCodeScanned
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {}
}

/// AVFoundation keeps a reference from the preview layer. Finish configuration
/// on the main actor first, then access the session only on this serial queue.
private final class CameraCapture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.caffeinate.camera", qos: .userInitiated)
    private let session: AVCaptureSession

    @MainActor init(session: AVCaptureSession) {
        self.session = session
    }

    func setRunning(_ running: Bool) {
        queue.async { [self] in
            guard session.isRunning != running else { return }
            if running { session.startRunning() } else { session.stopRunning() }
        }
    }
}

private final class QRScannerViewController: UIViewController, @MainActor AVCaptureMetadataOutputObjectsDelegate {
    weak var diagnostics: PhoneDiagnostics?
    var fallback: String?
    var onCodeScanned: ((String) -> Void)?

    private var capture: CameraCapture?
    private var visible = false
    private var permissionRequested = false
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didScan = false
    private let statusLabel = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .secondarySystemBackground

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabel
        view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24)
        ])
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        visible = true
        if let capture {
            capture.setRunning(true)
        } else if !permissionRequested {
            checkPermissionAndConfigure()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        visible = false
        capture?.setRunning(false)
    }

    // UIKit can configure the camera during a SwiftUI update. Defer publication
    // and pass only the outcome, never a capture, code or error description.
    private func recordCamera(_ outcome: PhoneDiagnostics.Outcome, reason: PhoneDiagnostics.Reason? = nil) {
        Task { @MainActor [weak diagnostics] in
            diagnostics?.record(.camera, outcome, reason: reason)
        }
    }

    private func checkPermissionAndConfigure() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            permissionRequested = true
            recordCamera(.pending)
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor [weak self] in
                    self?.permissionRequested = false
                    if granted {
                        self?.configureSession()
                    } else {
                        self?.recordCamera(.failed, reason: .denied)
                        self?.statusLabel.text = self?.fallback ?? String(localized: "Allow camera access in Settings or use Paste Code to pair.")
                    }
                }
            }
        default:
            recordCamera(.unavailable, reason: .denied)
            statusLabel.text = fallback ?? String(localized: "Camera access is restricted. Check Settings or use Paste Code.")
        }
    }

    private func configureSession() {
        guard visible, capture == nil else { return }
        let session = AVCaptureSession()
        guard let device = AVCaptureDevice.default(for: .video) else {
            recordCamera(.unavailable, reason: .cameraUnavailable)
            statusLabel.text = fallback ?? String(localized: "No camera available. Use Paste Code to pair.")
            return
        }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                recordCamera(.failed, reason: .unsupported)
                statusLabel.text = String(localized: "Couldn’t set up the camera input.")
                return
            }
            session.addInput(input)

            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else {
                recordCamera(.failed, reason: .unsupported)
                statusLabel.text = String(localized: "Couldn’t set up the QR code reader.")
                return
            }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]

            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.insertSublayer(layer, at: 0)
            self.previewLayer = layer
            statusLabel.isHidden = true

            let capture = CameraCapture(session: session)
            self.capture = capture
            capture.setRunning(true)
            recordCamera(.started)
        } catch {
            recordCamera(.failed, reason: .other)
            statusLabel.text = String(localized: "Couldn’t start the camera. \(error.localizedDescription)")
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard visible, !didScan,
              let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = readable.stringValue,
              !value.isEmpty else {
            return
        }
        didScan = true
        recordCamera(.succeeded)
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
        onCodeScanned?(value)
        // Allow retry after 2 seconds if pairing fails
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.didScan = false
        }
    }
}
