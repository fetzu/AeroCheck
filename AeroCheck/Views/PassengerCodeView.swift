import AVFoundation
import CoreImage.CIFilterBuiltins
import SwiftUI

// One scan and a passenger follows: the pilot's page with the code, and the passenger's scanner. The link itself is
// `CompanionCodeLink`. (6.12.0)

// MARK: - The pilot's page

/// This flight's code, as large as the page allows. It lets a new device in for as long as it is here. The same code leads
/// to the App Store on a phone that has no AéroCheck.
struct PassengerCodeView: View {
    @ObservedObject var manager: CompanionConnectivityManager
    @Environment(AppState.self) private var appState
    @Environment(\.cockpitTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var mayKeep = false
    @State private var isPairing = false

    private var guests: [CompanionFollower] { manager.followers.filter(\.isByCode) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    if manager.localNetworkDenied {
                        LocalNetworkDenied()
                    } else if let code = manager.flightCode?.code, let image = Self.image(of: code.url) {
                        Image(uiImage: image)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .padding(18)
                            .background(RoundedRectangle(cornerRadius: 20).fill(Color.white))   // whatever the theme: a camera reads it
                            .frame(maxWidth: 400)
                            .accessibilityLabel(L10n.PassengerCode.scanThis)
                            .accessibilityIdentifier("passengerCode.image")
                    }
                    Text(L10n.PassengerCode.scanThis)
                        .font(.aero(size: CockpitType.row, weight: .semibold))
                        .foregroundColor(theme.textPrimary)
                    // Its place is there before anybody came: the code doesn't move under the camera.
                    Label("\(L10n.Companion.whoFollows) · " + L10n.Companion.followingCount(manager.followingCount, of: manager.mostFollowers), systemImage: "checkmark.circle.fill")
                        .font(.aero(size: CockpitType.row, weight: .semibold))
                        .foregroundColor(theme.onTarget)
                        .opacity(guests.isEmpty ? 0 : 1)
                        .accessibilityHidden(guests.isEmpty)
                        .accessibilityIdentifier("passengerCode.following")
                    note(L10n.PassengerCode.whatItGives)
                    CompanionKeepTick(isOn: $mayKeep)
                    note(L10n.PassengerCode.noAppYet)
                    if manager.isWiFiAwareSupported,
                       CompanionAskRule.asksAtOnce(isFlightActive: appState.isFlightActive, phase: appState.currentPhase) {
                        CompanionChoiceButton(title: L10n.PassengerCode.pairInstead) {
                            manager.invitePassenger(mayKeep: mayKeep)
                            isPairing = true
                        }
                        .accessibilityIdentifier("passengerCode.pairInstead")
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 560)
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .background(theme.background)
            .navigationTitle(L10n.Companion.letPassengerFollow)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.Button.close) { dismiss() } }
            }
        }
        .onAppear { manager.showCode(mayKeep: mayKeep) }
        .onDisappear { manager.hideCode() }
        .onChange(of: mayKeep) { _, may in manager.setCodeMayKeep(may) }
        .modifier(CompanionPairingCover(isPresented: $isPairing, manager: manager, isForAPassenger: true))
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.aero(size: CockpitType.label))
            .foregroundColor(theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    static func image(of url: URL) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// iOS asked about the local network and the answer was no: nothing here works until it is a yes.
struct LocalNetworkDenied: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark").font(.system(size: 36, weight: .semibold)).foregroundColor(.aviationGold)
                .accessibilityHidden(true)
            Text(L10n.PassengerCode.localNetwork)
                .font(.aero(.body))
                .foregroundColor(.primaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(L10n.PassengerCode.openSettings) {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            .font(.aero(.body).weight(.semibold))
            .frame(minHeight: 44)
        }
        .padding(20)
        .frame(maxWidth: 440)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.cardBackground))
        .accessibilityIdentifier("passengerCode.localNetwork")
    }
}

// MARK: - The passenger's scanner

/// For a passenger who is in the app already; from outside, the iPhone's own Camera opens the app with the same code.
struct PassengerScanner: View {
    let onCode: (CompanionCode) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var isAllowed: Bool? = AVCaptureDevice.authorizationStatus(for: .video) == .authorized ? true : nil
    @State private var isAnotherCode = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                Color.black.ignoresSafeArea()
                if isAllowed == true {
                    CodeCamera { text in
                        guard let code = URL(string: text).flatMap(CompanionCode.init) else {
                            isAnotherCode = true
                            return false
                        }
                        dismiss()
                        onCode(code)
                        return true
                    }
                    .ignoresSafeArea()
                }
                Text(isAllowed == false ? L10n.PassengerCode.noCamera
                     : isAnotherCode ? L10n.PassengerCode.anotherCode : L10n.PassengerCode.pointAtTheCode)
                    .font(.aero(.headline))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .padding(16)
                    .frame(maxWidth: 480)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.7)))
                    .padding(20)
                    .accessibilityIdentifier("scanner.hint")
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.Button.cancel) { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
        .task { if isAllowed == nil { isAllowed = await AVCaptureDevice.requestAccess(for: .video) } }
    }
}

/// The back camera, reading QR codes until `onText` takes one.
private struct CodeCamera: UIViewRepresentable {
    let onText: (String) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(onText: onText) }

    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        view.layer.videoGravity = .resizeAspectFill
        view.layer.session = context.coordinator.session
        context.coordinator.start()
        return view
    }

    func updateUIView(_ view: Preview, context: Context) {}

    static func dismantleUIView(_ view: Preview, coordinator: Coordinator) { coordinator.stop() }

    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        override var layer: AVCaptureVideoPreviewLayer { super.layer as! AVCaptureVideoPreviewLayer }

        /// The picture turns with the device: an iPad scans on its side too.
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let connection = layer.connection, let orientation = window?.windowScene?.interfaceOrientation else { return }
            let angle: CGFloat = switch orientation {
            case .landscapeRight: 0
            case .landscapeLeft: 180
            case .portraitUpsideDown: 270
            default: 90
            }
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "com.fetzu.aerocheck.code-camera")
        private let onText: (String) -> Bool
        private var isDone = false

        init(onText: @escaping (String) -> Bool) { self.onText = onText }

        func start() {
            guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                  let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
            queue.async { [session] in session.startRunning() }
        }

        func stop() { queue.async { [session] in session.stopRunning() } }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !isDone, let text = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            isDone = onText(text)
        }
    }
}
