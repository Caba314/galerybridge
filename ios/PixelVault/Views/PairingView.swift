import AVFoundation
import SwiftUI

struct PairingView: View {
    @ObservedObject var engine: SyncEngine
    var showsDismissButton: Bool = false
    @Environment(\.dismiss) private var dismiss

    @State private var deviceNameInput: String = ""
    @State private var hostInput: String = ""
    @State private var portInput: String = "8443"
    @State private var pairingCodeInput: String = ""
    @State private var remoteHostInput: String = ""
    @State private var remotePortInput: String = "8443"
    @State private var isPairing: Bool = false
    @State private var showManualPairing: Bool = false
    @State private var showAdvancedNetwork: Bool = false
    @State private var showQrScanner: Bool = false
    @State private var qrErrorMessage: String?

    private var trimmedHost: String {
        hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedCode: String {
        pairingCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var parsedPort: Int {
        Int(portInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    private var disabledReason: String? {
        if isPairing {
            return L10n.t("Vinculando...", "Pairing...")
        }
        if trimmedHost.isEmpty {
            return L10n.t(
                "Selecciona tu dispositivo receptor en Wi-Fi o escribe su IP en Opciones avanzadas.",
                "Select your receiver device on Wi-Fi or enter its IP in Manual IP & port.",
            )
        }
        if !(1...65535).contains(parsedPort) {
            return L10n.t("Puerto inválido.", "Invalid port.")
        }
        if trimmedCode.count != 6 {
            return L10n.t(
                "Ingresa el código de 6 dígitos que muestra tu dispositivo receptor.",
                "Enter the 6-digit code shown on your receiver device.",
            )
        }
        return nil
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                qrScannerCard

                if let error = qrErrorMessage ?? engine.lastError, !showManualPairing {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.red)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                    .liquidGlassCard(cornerRadius: 16)
                }

                manualPairingDisclosure
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle(L10n.t("Vincular receptor", "Pair Receiver"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDismissButton {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Cerrar", "Close")) {
                        dismiss()
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    engine.discovery.restart()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel(L10n.t("Buscar receptor en Wi-Fi", "Search for receiver on Wi-Fi"))
            }
        }
        .sheet(isPresented: $showQrScanner) {
            QrScannerSheetView { scannedString in
                showQrScanner = false
                handleScannedQr(scannedString)
            } onCancel: {
                showQrScanner = false
            }
            .preferredColorScheme(.dark)
        }
        .onAppear {
            prefillFromDiscoveryIfEmpty(engine.discovery.discoveredPixels)
        }
        .onChange(of: engine.discovery.discoveredPixels) { _, pixels in
            prefillFromDiscoveryIfEmpty(pixels)
        }
    }

    private var qrScannerCard: some View {
        VStack(spacing: 16) {
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.blue)
                .frame(width: 72, height: 72)
                .background(Color.blue.opacity(0.12), in: Circle())

            VStack(spacing: 6) {
                Text(L10n.t("Conecta con tu dispositivo receptor", "Connect to your receiver device"))
                    .font(.title3.weight(.semibold))
                Text(
                    L10n.t(
                        "Abre GaleryBridge en tu dispositivo receptor y escanea el código QR para comenzar el respaldo automático en calidad original.",
                        "Open GaleryBridge on your receiver device and scan the QR code to start automatic original-quality backup.",
                    ),
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                showQrScanner = true
            } label: {
                HStack(spacing: 8) {
                    if isPairing {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "qrcode.viewfinder")
                    }
                    Text(isPairing ? L10n.t("Vinculando...", "Pairing...") : L10n.t("Escanear código QR", "Scan QR code"))
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .liquidProminentButtonStyle()
            .tint(.blue)
            .disabled(isPairing)

            VStack(spacing: 6) {
                Text(
                    L10n.t(
                        "Al continuar aceptas los Términos de Servicio y la Política de Privacidad. Verifica siempre tus respaldos antes de liberar espacio local.",
                        "By continuing you agree to the Terms of Service and Privacy Policy. Always verify your backups before freeing local storage.",
                    ),
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

                HStack(spacing: 12) {
                    if let termsURL = URL(string: "https://caba314.github.io/galerybridge/terms.html") {
                        Link(L10n.t("Términos", "Terms"), destination: termsURL)
                            .font(.caption2.weight(.medium))
                    }
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if let privacyURL = URL(string: "https://caba314.github.io/galerybridge/privacy.html") {
                        Link(L10n.t("Privacidad", "Privacy"), destination: privacyURL)
                            .font(.caption2.weight(.medium))
                    }
                }
            }
            .padding(.top, 4)
        }
        .padding(22)
        .liquidGlassCard(cornerRadius: 22)
    }

    private var manualPairingDisclosure: some View {
        DisclosureGroup(isExpanded: $showManualPairing) {
            VStack(spacing: 14) {
                discoveredSection
                credentialsSection
                advancedSection
                pairActionSection
            }
            .padding(.top, 12)
        } label: {
            Text(L10n.t("Vincular manualmente con código", "Pair manually with code"))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .tint(.secondary)
        .padding(16)
        .liquidGlassCard(cornerRadius: 18)
    }

    private func handleScannedQr(_ raw: String) {
        qrErrorMessage = nil
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              (url.scheme?.lowercased() == "galerybridge" || url.scheme?.lowercased() == "pixelvault"),
              url.host?.lowercased() == "pair" else {
            qrErrorMessage = L10n.t(
                "El código QR escaneado no corresponde a GaleryBridge.",
                "The scanned QR code is not a valid GaleryBridge code.",
            )
            return
        }
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            for item in comps.queryItems ?? [] {
                let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !value.isEmpty else { continue }
                switch item.name.lowercased() {
                case "host": hostInput = value
                case "port": portInput = value; remotePortInput = value
                case "code": pairingCodeInput = value
                case "remote": remoteHostInput = value
                default: break
                }
            }
        }
        Task {
            isPairing = true
            let ok = await engine.pairFromQrURL(url, deviceName: deviceNameInput)
            isPairing = false
            if ok {
                pairingCodeInput = ""
                if engine.authorizationStatus == .notDetermined {
                    await engine.requestPhotoAuthorization()
                }
                if showsDismissButton {
                    dismiss()
                }
            }
        }
    }

    private var discoveredSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("En tu Wi-Fi", "On your Wi-Fi"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if engine.discovery.isSearching {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if engine.discovery.discoveredPixels.isEmpty {
                HStack(spacing: 8) {
                    Text(
                        engine.discovery.discoveryError
                            ?? L10n.t(
                                "Buscando tu dispositivo receptor en el mismo Wi-Fi...",
                                "Searching for your receiver device on the same Wi-Fi...",
                            ),
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button(L10n.t("Buscar", "Search")) {
                        engine.discovery.restart()
                    }
                    .font(.caption.weight(.medium))
                }
            } else {
                ForEach(engine.discovery.discoveredPixels) { pixel in
                    let isSelected = hostInput == pixel.host && portInput == String(pixel.port)
                    Button {
                        hostInput = pixel.host
                        portInput = String(pixel.port)
                        if remotePortInput.isEmpty {
                            remotePortInput = String(pixel.port)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "smartphone")
                                .font(.subheadline)
                                .foregroundStyle(isSelected ? .green : .secondary)
                            Text(pixel.alias ?? pixel.name)
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected ? Color.green : Color.secondary)
                        }
                        .padding(.vertical, 8)
                        .padding(.horizontal, 12)
                        .background(
                            (isSelected ? Color.green.opacity(0.14) : Color.white.opacity(0.05)),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous),
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var credentialsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            LabeledLiquidField(
                label: L10n.t("Código de 6 dígitos", "6-digit code"),
                placeholder: "000000",
                text: $pairingCodeInput,
                keyboard: .numberPad,
            )

            LabeledLiquidField(
                label: L10n.t("Nombre de este iPhone (opcional)", "Name for this iPhone (optional)"),
                placeholder: UIDevice.current.name,
                text: $deviceNameInput,
                keyboard: .default,
                autocapitalization: .words,
            )
        }
    }

    private var advancedSection: some View {
        DisclosureGroup(isExpanded: $showAdvancedNetwork) {
            VStack(spacing: 10) {
                LabeledLiquidField(
                    label: L10n.t("Dirección IP del receptor", "Receiver IP address"),
                    placeholder: "192.168.x.x",
                    text: $hostInput,
                    keyboard: .asciiCapable,
                )
                LabeledLiquidField(
                    label: L10n.t("Puerto", "Port"),
                    placeholder: "8443",
                    text: $portInput,
                    keyboard: .numberPad,
                )
                LabeledLiquidField(
                    label: L10n.t("IP remota / Tailscale (opcional)", "Remote IP / Tailscale (optional)"),
                    placeholder: "100.x.x.x",
                    text: $remoteHostInput,
                    keyboard: .asciiCapable,
                )
            }
            .padding(.top, 8)
        } label: {
            Text(L10n.t("IP y puerto manual", "Manual IP & port"))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .tint(.secondary)
    }

    private var pairActionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = qrErrorMessage ?? engine.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                Task {
                    isPairing = true
                    let resolvedRemotePort = Int(remotePortInput.trimmingCharacters(in: .whitespacesAndNewlines))
                        ?? parsedPort
                    let ok = await engine.pairWithPixel(
                        host: hostInput,
                        port: parsedPort > 0 ? parsedPort : 8443,
                        pairingCode: pairingCodeInput,
                        remoteHost: remoteHostInput,
                        remotePort: resolvedRemotePort > 0 ? resolvedRemotePort : 8443,
                        deviceName: deviceNameInput,
                    )
                    isPairing = false
                    if ok {
                        pairingCodeInput = ""
                        if engine.authorizationStatus == .notDetermined {
                            await engine.requestPhotoAuthorization()
                        }
                        if showsDismissButton {
                            dismiss()
                        }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if isPairing {
                        ProgressView()
                    }
                    Text(isPairing ? L10n.t("Vinculando...", "Pairing...") : L10n.t("Vincular", "Pair"))
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .liquidProminentButtonStyle()
            .disabled(disabledReason != nil)

            if let reason = disabledReason {
                DisabledHintLabel(reason: reason)
            }
        }
    }

    private func prefillFromDiscoveryIfEmpty(_ pixels: [DiscoveredPixel]) {
        if hostInput.isEmpty, let first = pixels.first {
            hostInput = first.host
            portInput = String(first.port)
            if remotePortInput.isEmpty || remotePortInput == "8443" {
                remotePortInput = String(first.port)
            }
        }
    }
}

private struct QrScannerSheetView: View {
    let onScan: (String) -> Void
    let onCancel: () -> Void
    @State private var cameraError: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let cameraError {
                    VStack(spacing: 14) {
                        Image(systemName: "camera.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(cameraError)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Button(L10n.t("Abrir Ajustes", "Open Settings")) {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .liquidProminentButtonStyle()
                        .tint(.blue)
                    }
                } else {
                    QrCameraRepresentable(
                        onScan: onScan,
                        onError: { cameraError = $0 },
                    )
                    .ignoresSafeArea()

                    VStack {
                        Spacer()
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .stroke(Color.white.opacity(0.85), lineWidth: 2)
                            .frame(width: 240, height: 240)
                        Text(L10n.t("Apunta al código QR en tu dispositivo receptor", "Point at the QR code on your receiver device"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Color.black.opacity(0.65), in: Capsule())
                            .padding(.top, 20)
                        Spacer()
                    }
                }
            }
            .navigationTitle(L10n.t("Escanear QR", "Scan QR"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Cancelar", "Cancel"), action: onCancel)
                }
            }
        }
    }
}

private struct QrCameraRepresentable: UIViewControllerRepresentable {
    let onScan: (String) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> QrScannerViewController {
        let vc = QrScannerViewController()
        vc.onScan = onScan
        vc.onError = onError
        return vc
    }

    func updateUIViewController(_ uiViewController: QrScannerViewController, context: Context) {}
}

private final class QrScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScan: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.pixelvault.ios.qrscanner")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var hasDeliveredResult = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        checkPermissionAndConfigure()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sessionQueue.async { [weak self] in
            if self?.session.isRunning == true {
                self?.session.stopRunning()
            }
        }
    }

    private func checkPermissionAndConfigure() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureSession()
                    } else {
                        self?.onError?(
                            L10n.t(
                                "Permite acceso a la cámara en Ajustes para escanear el código QR.",
                                "Allow camera access in Settings to scan the QR code.",
                            ),
                        )
                    }
                }
            }
        default:
            onError?(
                L10n.t(
                    "Permite acceso a la cámara en Ajustes para escanear el código QR.",
                    "Allow camera access in Settings to scan the QR code.",
                ),
            )
        }
    }

    private func configureSession() {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            onError?(
                L10n.t(
                    "No se pudo iniciar la cámara en este dispositivo.",
                    "Could not start the camera on this device.",
                ),
            )
            return
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            onError?(
                L10n.t(
                    "No se pudo configurar el lector QR.",
                    "Could not configure the QR scanner.",
                ),
            )
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
        output.metadataObjectTypes = [.qr]

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview

        sessionQueue.async { [weak self] in
            self?.session.startRunning()
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection,
    ) {
        guard !hasDeliveredResult,
              let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = obj.stringValue,
              !value.isEmpty else {
            return
        }
        hasDeliveredResult = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        sessionQueue.async { [weak self] in
            self?.session.stopRunning()
        }
        onScan?(value)
    }
}
