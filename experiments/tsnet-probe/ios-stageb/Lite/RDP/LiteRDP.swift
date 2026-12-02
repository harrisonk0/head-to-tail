import CoreGraphics
import SwiftUI
import UIKit

private struct RDPSettings {
    var host: String
    var port = ""
    var user = ""
    var password = ""
    var domain = ""

    var endpoint: (host: String, port: UInt16, address: String)? {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty,
              !host.contains(where: { $0.isWhitespace || "/@?#".contains($0) }),
              let number = port.isEmpty ? 3389 : UInt16(port), number > 0 else { return nil }
        return (host, number, (host.contains(":") ? "[\(host)]" : host) + ":\(number)")
    }
}

private final class RDPHandle: @unchecked Sendable {
    let pointer: OpaquePointer
    init(_ pointer: OpaquePointer) { self.pointer = pointer }
    deinit { h2t_rdp_destroy(pointer) }
    func run() { h2t_rdp_run(pointer) }
    func stop() { h2t_rdp_stop(pointer) }
}

@MainActor
private final class RDPSession: ObservableObject {
    @Published private(set) var image: UIImage?
    @Published private(set) var connecting = false
    @Published private(set) var connected = false
    @Published private(set) var error = ""
    @Published private(set) var untrusted = ""
    private var handle: RDPHandle?
    private var token = UUID()
    private var pinKey = ""
    private var frame: UInt64 = 0
    private var deadline = Date.distantFuture

    func connect(_ settings: RDPSettings, scope: String) {
        guard let endpoint = settings.endpoint, !settings.user.isEmpty, !settings.password.isEmpty else { return }
        stop()
        let request = token
        error = ""
        untrusted = ""
        connecting = true
        pinKey = "liteRDP:" + scope + "|" + endpoint.address.lowercased()
        let fingerprint = UserDefaults.standard.string(forKey: pinKey) ?? ""
        deadline = Date().addingTimeInterval(40)
        Task {
            let reply = await LiteBridge.command(.init(action: "rdp", address: endpoint.address))
            guard token == request else {
                if reply.id != 0 { close(Int32(reply.id)) }
                return
            }
            guard reply.id != 0 else {
                error = reply.error.isEmpty ? "Could not reach the RDP server." : reply.error
                connecting = false
                return
            }
            guard let pointer = h2t_rdp_create(Int32(reply.id), endpoint.host, endpoint.port,
                settings.user, settings.password, settings.domain, fingerprint) else {
                error = "Could not initialize Remote Desktop."
                connecting = false
                return
            }
            let client = RDPHandle(pointer)
            handle = client
            Task.detached(priority: .userInitiated) { client.run() }
        }
    }

    func trust() {
        guard !untrusted.isEmpty else { return }
        UserDefaults.standard.set(untrusted, forKey: pinKey)
        untrusted = ""
    }

    func decline() { untrusted = "" }

    func stop() {
        token = UUID()
        handle?.stop()
        handle = nil
        connecting = false
        connected = false
        image = nil
        frame = 0
    }

    func refresh() {
        if connecting, Date() >= deadline {
            stop()
            error = "The RDP connection timed out."
            return
        }
        guard let handle else { return }
        var description = [CChar](repeating: 0, count: 256)
        var fingerprint = [CChar](repeating: 0, count: 65)
        let state = h2t_rdp_status(handle.pointer, &description, description.count, &fingerprint, fingerprint.count)
        if state == 1, !connected { connected = true; connecting = false }
        if state < 0 || state == 2 {
            stop()
            error = String(cString: description)
            if state == 2 { untrusted = String(cString: fingerprint) }
            return
        }
        var width: UInt32 = 0, height: UInt32 = 0
        guard let buffer = h2t_rdp_frame(handle.pointer, &width, &height, &frame) else { return }
        let row = Int(width) * 4
        let size = row * Int(height)
        let data = Data(bytesNoCopy: buffer, count: size, deallocator: .free)
        guard let pixels = CGDataProvider(data: data as CFData),
              let picture = CGImage(width: Int(width), height: Int(height), bitsPerComponent: 8,
                 bitsPerPixel: 32, bytesPerRow: row, space: CGColorSpaceCreateDeviceRGB(),
                 bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)],
                 provider: pixels, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return }
        image = UIImage(cgImage: picture)
    }

    func click(x: UInt16, y: UInt16, right: Bool) {
        guard let handle, connected else { return }
        let button: UInt16 = right ? 0x2000 : 0x1000
        h2t_rdp_mouse(handle.pointer, 0x0800, x, y)
        h2t_rdp_mouse(handle.pointer, button | 0x8000, x, y)
        h2t_rdp_mouse(handle.pointer, button, x, y)
    }

    func type(_ text: String) -> String {
        guard let handle, connected else { return text }
        let units = Array(text.utf16)
        let sent = units.withUnsafeBufferPointer { h2t_rdp_text(handle.pointer, $0.baseAddress, $0.count) }
        return String(decoding: units.dropFirst(sent), as: UTF16.self)
    }

    func virtualKey(_ key: Int32, released: Bool?) {
        guard let handle, connected else { return }
        let release: Int32 = released.map { $0 ? 1 : 0 } ?? -1
        h2t_rdp_virtual_key(handle.pointer, UInt32(bitPattern: key), release)
    }

    func unicodeKey(_ key: Int32) {
        guard let handle, connected, let unit = UInt16(exactly: key) else { return }
        [unit].withUnsafeBufferPointer { _ = h2t_rdp_text(handle.pointer, $0.baseAddress, $0.count) }
    }

    func key(_ scanCode: UInt16) {
        guard let handle, connected else { return }
        h2t_rdp_key(handle.pointer, scanCode)
    }
}

struct LiteRDP: View {
    @EnvironmentObject private var presets: LitePresets
    @ObservedObject var vpn: H2TVPNController
    @StateObject private var session = RDPSession()
    @State private var settings: RDPSettings
    @State private var trustPrompt = false
    @State private var rightClick = false
    @State private var showKeyboard = false
    @State private var text = ""

    init(vpn: H2TVPNController, host: String, preset: LitePreset? = nil) {
        self.vpn = vpn
        let details = preset?.details ?? LiteConnection(host: host)
        _settings = State(initialValue: RDPSettings(host: details.host, port: details.port,
            user: details.username, password: details.password, domain: details.domain))
    }

    private var activePreset: LitePreset {
        LitePreset(tool: .rdp, scope: vpn.connectionScope, details: LiteConnection(host: settings.host,
            port: settings.port, username: settings.user, password: settings.password, domain: settings.domain))
    }

    var body: some View {
        Group {
            if session.connected {
                VStack(spacing: 0) {
                    desktop
                    H2TAdaptiveRow {
                        Button {
                            showKeyboard.toggle()
                        } label: {
                            Label(showKeyboard ? "Hide special keys" : "Show special keys",
                                  systemImage: "keyboard").h2tTouchTarget()
                        }
                        Button {
                            rightClick.toggle()
                        } label: {
                            Text(rightClick ? "Cancel right click" : "Right-click next tap").h2tTouchTarget()
                        }
                        .accessibilityHint("Applies only to the next tap on the remote desktop")
                    }.buttonStyle(.bordered).padding(.horizontal)
                    if showKeyboard {
                        FreeRDPKeyPanel(session: session).frame(height: 175)
                    }
                    H2TAdaptiveRow(spacing: 8) {
                        TextField("Type on the remote computer", text: $text)
                            .h2tInput().textFieldStyle(.roundedBorder).onSubmit(send)
                            .frame(maxWidth: .infinity)
                        Button(action: send) { Text("Send").h2tTouchTarget() }.disabled(text.isEmpty)
                    }.padding(.horizontal)
                }
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Disconnect") { session.stop() }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) { LiteSaveService(preset: activePreset) }
                }
            } else {
                Form {
                    Section("Windows computer") {
                        Group {
                            TextField("Host or tailnet IP", text: $settings.host).h2tInput()
                            TextField("Port (3389)", text: $settings.port).keyboardType(.numberPad)
                            TextField("Username", text: $settings.user).h2tInput()
                            TextField("Domain (optional)", text: $settings.domain).h2tInput()
                            SecureField("Password", text: $settings.password)
                        }.disabled(session.connecting || trustPrompt)
                        if session.connecting {
                            ProgressView("Connecting…")
                            Button("Cancel", role: .cancel) { session.stop() }
                        } else {
                            Button("Connect") { session.connect(settings, scope: vpn.bookmarkScope) }
                                .disabled(!vpn.running || settings.endpoint == nil || settings.user.isEmpty || settings.password.isEmpty)
                        }
                    }
                    if !session.error.isEmpty { H2TInlineIssue(message: session.error) }
                }
            }
        }
        .navigationTitle("Remote Desktop (RDP)")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            session.stop()
            settings.password = ""
        }
        .onChange(of: vpn.running) { if !$0 { session.stop() } }
        .onChange(of: session.connected) { if $0 { presets.remember(activePreset) } }
        .onChange(of: session.untrusted) { if !$0.isEmpty { trustPrompt = true } }
        .onReceive(Timer.publish(every: 0.08, on: .main, in: .common).autoconnect()) { _ in session.refresh() }
        .alert("Verify Windows certificate", isPresented: $trustPrompt) {
            Button("Cancel", role: .cancel) { session.decline() }
            Button("Trust and connect") {
                session.trust()
                session.connect(settings, scope: vpn.bookmarkScope)
            }
        } message: {
            Text("Compare this SHA-256 fingerprint with the Windows computer before continuing.\n\n" + session.untrusted)
        }
    }

    private var desktop: some View {
        GeometryReader { geometry in
            if let image = session.image, let bitmap = image.cgImage {
                let scale = min(geometry.size.width / image.size.width, geometry.size.height / image.size.height)
                FreeRDPDisplay(image: image, session: session)
                    .frame(width: image.size.width * scale, height: image.size.height * scale)
                    .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                        guard scale > 0 else { return }
                        let point = value.location
                        session.click(x: UInt16(max(0, min(Double(bitmap.width - 1), point.x / scale))),
                                      y: UInt16(max(0, min(Double(bitmap.height - 1), point.y / scale))),
                                      right: rightClick)
                        rightClick = false
                    })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Remote desktop")
            }
        }.background(.black)
    }

    private func send() {
        guard !text.isEmpty else { return }
        text = session.type(text)
    }
}


// The upstream iFreeRDP Metal view and key panel receive frames and send input
// through Lite's existing direct RDP session.
private struct FreeRDPDisplay: UIViewRepresentable {
    let image: UIImage
    let session: RDPSession

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> RDPSessionView {
        let view = RDPSessionView(frame: .zero)
        view.hardwareKeyboardActive = true
        view.virtualKeyHandler = { key, up in session.virtualKey(key, released: up) }
        return view
    }

    func updateUIView(_ view: RDPSessionView, context: Context) {
        guard context.coordinator.lastImage !== image, let frame = image.cgImage else { return }
        context.coordinator.lastImage = image
        view.updateFrame(image: frame)
    }

    final class Coordinator { var lastImage: UIImage? }
}

private struct FreeRDPKeyPanel: UIViewRepresentable {
    let session: RDPSession

    func makeCoordinator() -> Coordinator { Coordinator(session) }

    func makeUIView(context: Context) -> AdvancedKeyboardView {
        AdvancedKeyboardView(frame: CGRect(x: 0, y: 0, width: 360, height: 175),
                             delegate: context.coordinator)
    }

    func updateUIView(_ view: AdvancedKeyboardView, context: Context) {}

    final class Coordinator: NSObject, AdvancedKeyboardDelegate {
        let session: RDPSession
        init(_ session: RDPSession) { self.session = session }
        func advancedKeyPressedVKey(_ key: Int32) {
            Task { @MainActor in session.virtualKey(key, released: nil) }
        }
        func advancedKeyPressedUnicode(_ key: Int32) {
            Task { @MainActor in session.unicodeKey(key) }
        }
    }
}
