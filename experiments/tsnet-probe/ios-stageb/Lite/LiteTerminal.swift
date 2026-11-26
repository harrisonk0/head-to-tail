import SwiftUI
import WebKit

struct LiteTerminal: View {
    @ObservedObject var vpn: H2TVPNController
    @State private var connection: LiteConnection
    @State private var sessionID: UInt64 = 0
    @State private var generation = UUID()
    @State private var busy = false
    @State private var error = ""
    @State private var pendingRequest: LiteRequest?
    @State private var fingerprint = ""
    @State private var showingTrust = false

    init(vpn: H2TVPNController, host: String = "") {
        self.vpn = vpn
        _connection = State(initialValue: LiteConnection(host: host))
    }

    var body: some View {
        Group {
            if sessionID > 0 {
                TerminalWebView(sessionID: sessionID) { error = $0 }.id(sessionID)
                    .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Close", action: disconnect) } }
            } else {
                Form {
                    Section("SSH server") {
                        LiteConnectionFields(connection: $connection, smb: false)
                        Button(busy ? "Connecting…" : "Open terminal") {
                            if let request = connection.request("ssh") { connect(request) }
                        }.disabled(!vpn.running || busy || connection.request("ssh") == nil)
                    }
                    if !vpn.running { Text("Connect to Headscale to open a terminal.") }
                    if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                }
            }
        }
        .navigationTitle("SSH terminal")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear(perform: disconnect)
        .onChange(of: vpn.running) { if !$0 { disconnect() } }
        .confirmationDialog("Verify SSH host key", isPresented: $showingTrust, titleVisibility: .visible) {
            Button("Trust and retry") {
                guard var request = pendingRequest else { return }
                LiteConnection.trust(fingerprint, address: request.address)
                request.fingerprint = fingerprint
                pendingRequest = nil
                connect(request)
            }
            Button("Cancel", role: .cancel) { pendingRequest = nil }
        } message: {
            Text(fingerprint + "\nCompare this fingerprint with the server before continuing.")
        }
    }

    private func connect(_ request: LiteRequest) {
        guard !busy else { return }
        busy = true
        error = ""
        let token = generation
        Task {
            let result = await LiteBridge.command(request)
            guard token == generation else {
                if result.id > 0 { _ = await LiteBridge.command(.init(action: "sshClose", id: result.id)) }
                return
            }
            busy = false
            if request.fingerprint.isEmpty, !result.fingerprint.isEmpty {
                pendingRequest = request
                fingerprint = result.fingerprint
                showingTrust = true
            } else if result.id > 0 {
                sessionID = result.id
            } else { error = result.error }
        }
    }

    private func disconnect() {
        generation = UUID()
        busy = false
        let old = sessionID
        sessionID = 0
        if old > 0 { Task { _ = await LiteBridge.command(.init(action: "sshClose", id: old)) } }
    }
}

private struct TerminalWebView: UIViewRepresentable {
    let sessionID: UInt64
    let report: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(id: sessionID, report: report) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "input")
        config.userContentController.add(context.coordinator, name: "resize")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        if let page = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Terminal") {
            view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.reader?.cancel()
        view.configuration.userContentController.removeAllScriptMessageHandlers()
        view.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        private let id: UInt64
        private let report: (String) -> Void
        private let input = DispatchQueue(label: "dev.headtotail.lite.terminal")
        var reader: Task<Void, Never>?

        init(id: UInt64, report: @escaping (String) -> Void) { self.id = id; self.report = report }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let allowed = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Terminal")
            decisionHandler(navigationAction.request.url == allowed ? .allow : .cancel)
        }

        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            reader?.cancel()
            reader = Task { [weak view, id, report] in
                while !Task.isCancelled, let view {
                    let chunk = await LiteBridge.command(.init(action: "sshRead", id: id))
                    guard !Task.isCancelled else { return }
                    if !chunk.output.isEmpty {
                        _ = try? await view.callAsyncJavaScript("appendBase64(data)", arguments: ["data": chunk.output], contentWorld: .page)
                    }
                    if chunk.ended || !chunk.error.isEmpty {
                        let message = Data("\r\n[Session ended]\r\n".utf8).base64EncodedString()
                        _ = try? await view.callAsyncJavaScript("appendBase64(data)", arguments: ["data": message], contentWorld: .page)
                        if !chunk.error.isEmpty { report(chunk.error) }
                        return
                    }
                    try? await Task.sleep(nanoseconds: 80_000_000)
                }
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.isFileURL == true else { return }
            switch (message.name, message.body) {
            case ("input", let text as String):
                let bytes = Data(text.utf8)
                input.async { [id] in LiteBridge.input(bytes, id: id) }
            case ("resize", let size as [Int]) where size.count == 2:
                Task { _ = await LiteBridge.command(.init(action: "sshResize", id: id, width: size[0], height: size[1])) }
            default: break
            }
        }
    }
}
