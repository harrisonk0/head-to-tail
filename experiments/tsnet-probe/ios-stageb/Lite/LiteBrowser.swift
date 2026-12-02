import Network
import SwiftUI
import WebKit

struct LiteBrowser: View {
    @EnvironmentObject private var presets: LitePresets
    @ObservedObject var vpn: H2TVPNController
    @State private var address: String
    @FocusState private var addressFocused: Bool
    @State private var route = "tailnet"
    @State private var page: BrowserPage?
    @State private var activePreset: LitePreset?
    @State private var error = ""
    @State private var loading = false
    @State private var generation = UUID()
    @State private var started = false
    @State private var navigation = BrowserNavigation()
    private let initialURL: String

    init(vpn: H2TVPNController, url: String = "", initialRoute: String = "tailnet") {
        self.vpn = vpn
        self.initialURL = url
        _address = State(initialValue: url)
        _route = State(initialValue: initialRoute)
    }

    private var exitNodes: [H2TDevice] { vpn.devices.filter { $0.exitNodeOption && $0.online } }

    var body: some View {
        Group { browser }
            .navigationTitle("Browser")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if page != nil {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button { navigation.back() } label: {
                            Label("Back a page", systemImage: "chevron.backward").labelStyle(.iconOnly).h2tTouchTarget()
                        }
                        Button { navigation.forward() } label: {
                            Label("Forward a page", systemImage: "chevron.forward").labelStyle(.iconOnly).h2tTouchTarget()
                        }
                        Button { navigation.reload() } label: {
                            Label("Reload page", systemImage: "arrow.clockwise").labelStyle(.iconOnly).h2tTouchTarget()
                        }
                    }
                }
                if let activePreset {
                    ToolbarItem(placement: .navigationBarTrailing) { LiteSaveService(preset: activePreset) }
                }
            }
            .onAppear {
                guard !started else { return }
                started = true
                if !initialURL.isEmpty { open() }
            }
            .onDisappear { stop(); started = false }
            .onChange(of: route) { _ in
                let shouldReload = page != nil || loading
                stop()
                if shouldReload { open(rebuild: true) }
            }
            .onChange(of: vpn.running) { running in
                if !running && route != "direct" { stop() }
            }
    }

    @ViewBuilder private var browser: some View {
        if #available(iOS 17, *) {
            VStack(alignment: .leading, spacing: 4) {
                H2TAdaptiveRow(spacing: 8) {
                    TextField("Website address", text: $address)
                        .h2tInput(url: true).onSubmit { open() }
                        .textFieldStyle(.roundedBorder).submitLabel(.go).focused($addressFocused)
                        .frame(minHeight: 44)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { open() } label: {
                        Text("Go").h2tTouchTarget()
                    }.disabled(loading || address.isEmpty)
                }
                Picker("Network route", selection: $route) {
                    Text("Direct").tag("direct")
                    Text("Tailnet").tag("tailnet")
                    ForEach(exitNodes) { Text("Exit node: " + $0.title).tag($0.id) }
                    if route != "direct", route != "tailnet", !exitNodes.contains(where: { $0.id == route }) {
                        Text("Exit node unavailable").tag(route)
                    }
                }
                .pickerStyle(.menu)
                .frame(minHeight: 44)
                .disabled(loading)
                .accessibilityHint("Choose which network this browser uses")
            }
            .padding(.horizontal)
            if !error.isEmpty { H2TInlineIssue(message: error).padding(.horizontal) }
            if let page {
                LiteWebView(page: page, navigation: navigation, report: { message in
                    if self.page?.id == page.id { error = message }
                }, updateAddress: { url in
                    guard self.page?.id == page.id,
                          let loaded = URL(string: url), loaded.user == nil, loaded.password == nil else { return }
                    if !addressFocused { address = url }
                    let selected = LitePreset(tool: .web, scope: vpn.connectionScope, address: url, route: route)
                    activePreset = selected
                    presets.remember(selected)
                }).id(page.id)
            } else if loading {
                ProgressView("Opening…").frame(maxHeight: .infinity)
            } else {
                H2TEmptyView(title: "Open a website", subtitle: "Use Tailnet for private sites or select an exit node.")
                    .frame(maxHeight: .infinity)
            }
        } else {
            Text("The in-app browser requires iOS or iPadOS 17.")
                .padding()
        }
    }

    private func stop() {
        generation = UUID()
        loading = false
        navigation.stop()
        if let page, let port = page.port { release(port: port, password: page.password) }
        page = nil
        activePreset = nil
    }

    private func release(port: UInt16, password: String) {
        Task { _ = await LiteBridge.command(.init(action: "stopBrowser", password: password, id: UInt64(port))) }
    }

    private func open(rebuild: Bool = false) {
        guard #available(iOS 17, *) else { return }
        addressFocused = false
        let typed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlText = typed.contains("://") ? typed : "https://" + typed
        guard let url = URL(string: urlText), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host?.isEmpty == false,
              url.user == nil, url.password == nil else {
            error = "Enter an HTTP or HTTPS address without credentials."
            return
        }
        guard !loading else { return }
        if !rebuild, page != nil, let view = navigation.view {
            error = ""
            navigation.load(url)
            return
        }
        let selected = route
        stop()
        let token = UUID()
        generation = token
        error = ""
        if selected == "direct" {
            page = BrowserPage(url: url, port: nil, password: "")
            return
        }
        guard vpn.running else { error = "Connect to Headscale first."; return }
        loading = true
        Task {
            var request = LiteRequest(action: "browser")
            request.exitID = selected == "tailnet" ? "" : selected
            let result = await LiteBridge.command(request)
            guard generation == token, route == selected else {
                if result.port != 0 { release(port: result.port, password: result.password) }
                return
            }
            loading = false
            if !result.error.isEmpty || result.port == 0 {
                error = result.error.isEmpty ? "The private browser route is unavailable." : result.error
            } else {
                page = BrowserPage(url: url, port: result.port, password: result.password)
            }
        }
    }

}

private struct BrowserPage {
    let id = UUID()
    let url: URL
    let port: UInt16?
    let password: String
}

final class BrowserNavigation {
    weak var view: WKWebView?
    func stop() { view?.stopLoading() }
    func load(_ url: URL) { view?.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)) }
    func back() { view?.goBack() }
    func forward() { view?.goForward() }
    func reload() { view?.reload() }
}

@available(iOS 17, *)
private struct LiteWebView: UIViewRepresentable {
    let page: BrowserPage
    let navigation: BrowserNavigation
    let report: (String) -> Void
    let updateAddress: (String) -> Void

    func makeCoordinator() -> Delegate { Delegate(report: report, updateAddress: updateAddress) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        if let port = page.port, let endpointPort = NWEndpoint.Port(rawValue: port) {
            var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: endpointPort))
            proxy.applyCredential(username: "headtotail", password: page.password)
            proxy.allowFailover = false
            config.websiteDataStore.proxyConfigurations = [proxy]
        }
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        navigation.view = view
        navigation.load(page.url)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Delegate) { view.stopLoading() }

    final class Delegate: NSObject, WKNavigationDelegate, WKUIDelegate {
        let report: (String) -> Void
        let updateAddress: (String) -> Void
        private var latest: WKNavigation?
        init(report: @escaping (String) -> Void, updateAddress: @escaping (String) -> Void) {
            self.report = report
            self.updateAddress = updateAddress
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let scheme = action.request.url?.scheme?.lowercased()
            decisionHandler(scheme == "https" || scheme == "http" ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            latest = navigation
            report("")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            failed(navigation, error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            failed(navigation, error)
        }

        private func failed(_ navigation: WKNavigation?, _ error: Error) {
            guard latest == nil || latest === navigation else { return }
            let failure = error as NSError
            if failure.domain == NSURLErrorDomain, failure.code == NSURLErrorCancelled { return }
            report("\(failure.localizedDescription) (\(failure.domain) \(failure.code))")
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard latest === navigation else { return }
            if let url = webView.url { updateAddress(url.absoluteString) }
            report("")
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let scheme = navigationAction.request.url?.scheme, ["https", "http"].contains(scheme) {
                webView.load(navigationAction.request)
            }
            return nil
        }
    }
}

struct LiteDesktop: View {
    @EnvironmentObject private var presets: LitePresets
    @ObservedObject var vpn: H2TVPNController
    private let preset: LitePreset?
    @State private var host = ""
    @State private var activePreset: LitePreset?
    @State private var port = ""
    @State private var error = ""
    @State private var page: VNCPage?
    @State private var busy = false
    @State private var generation = UUID()

    init(vpn: H2TVPNController, initialHost: String = "", preset: LitePreset? = nil) {
        self.vpn = vpn
        self.preset = preset
        _host = State(initialValue: preset?.details.host ?? initialHost)
        _port = State(initialValue: preset?.details.port ?? "")
    }

    var body: some View {
        Group {
            if let page {
                VNCWebView(page: page, report: { error = $0 }, connected: { username, password in
                    guard self.page?.url == page.url else { return }
                    let connection = LiteConnection(host: host, port: port, username: username, password: password)
                    let selected = LitePreset(tool: .vnc, scope: vpn.connectionScope, details: connection)
                    activePreset = selected
                    presets.remember(selected)
                })
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) { Button("Close", action: stop) }
                    if let activePreset {
                        ToolbarItem(placement: .navigationBarTrailing) { LiteSaveService(preset: activePreset) }
                    }
                }
            } else {
                Form {
                    Section {
                        TextField("Server", text: $host).h2tInput()
                        TextField("Port (5900)", text: $port).keyboardType(.numberPad)
                        if busy {
                            ProgressView("Connecting to VNC…")
                            Button("Cancel", role: .cancel, action: stop)
                        } else {
                            Button("Connect to VNC", action: connect).disabled(!vpn.running || host.isEmpty)
                        }
                    } header: {
                        Text("VNC")
                    } footer: {
                        if !vpn.running { Text("Connect to Headscale to reach a VNC server.") }
                    }
                    Section("RDP") {
                        NavigationLink("Open Windows Remote Desktop") { LiteRDP(vpn: vpn, host: host) }
                    }
                }
            }
            if !error.isEmpty { H2TInlineIssue(message: error).padding(.horizontal) }
        }
        .navigationTitle("Remote desktop")
        .onDisappear(perform: stop)
        .onChange(of: vpn.running) { if !$0 { stop() } }
    }

    private func stop() {
        generation = UUID()
        busy = false
        activePreset = nil
        if let page {
            release(port: page.port, secret: page.secret)
            self.page = nil
        }
    }

    private func release(port: UInt16, secret: String) {
        Task { _ = await LiteBridge.command(.init(action: "stopVNC", password: secret, id: UInt64(port))) }
    }

    private func connect() {
        guard !busy else { return }
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !address.isEmpty, !address.contains(where: { $0.isWhitespace || "/@?#".contains($0) }),
              let number = port.isEmpty ? 5900 : UInt16(port), number > 0,
              let resources = Bundle.main.resourceURL?.appendingPathComponent("noVNC") else {
            error = "Enter a VNC hostname or IP and a valid port."
            return
        }
        let endpoint = (address.contains(":") ? "[\(address)]" : address) + ":\(number)"
        let token = generation
        busy = true
        error = ""
        Task {
            let result = await LiteBridge.command(.init(action: "vnc", address: endpoint, local: resources.path))
            guard token == generation else {
                if result.port > 0 { release(port: result.port, secret: result.password) }
                return
            }
            busy = false
            if result.port > 0 {
                let cached = preset?.details ?? presets.recent(in: vpn.connectionScope).first {
                    $0.tool == .vnc && $0.details.host == host && $0.details.port == port
                }?.details
                page = VNCPage(port: result.port, secret: result.password,
                    username: cached?.host == host && cached?.port == port ? cached?.username ?? "" : "",
                    password: cached?.host == host && cached?.port == port ? cached?.password ?? "" : "")
            } else { error = result.error }
        }
    }
}

private struct VNCPage {
    let port: UInt16
    let secret: String
    let username: String
    let password: String
    var url: URL { URL(string: "http://127.0.0.1:\(port)/\(secret)/vnc.html")! }
}

private struct VNCWebView: UIViewRepresentable {
    let page: VNCPage
    let report: (String) -> Void
    let connected: (String, String) -> Void

    func makeCoordinator() -> Delegate { Delegate(page: page, report: report, connected: connected) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "liteVNCConnected")
        if let data = try? JSONEncoder().encode(["username": page.username, "password": page.password]),
           let scriptURL = try? JSONEncoder().encode(page.url.absoluteString) {
            let source = """
            if (location.href === \(String(decoding: scriptURL, as: UTF8.self))) {
                window.liteVNCSavedCredentials = JSON.parse(new TextDecoder().decode(
                    Uint8Array.from(atob("\(data.base64EncodedString())"), c => c.charCodeAt(0))));
            }
            """
            config.userContentController.addUserScript(WKUserScript(source: source,
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: page.url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Delegate) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "liteVNCConnected")
        view.stopLoading()
    }

    final class Delegate: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let page: VNCPage
        let report: (String) -> Void
        let connected: (String, String) -> Void
        init(page: VNCPage, report: @escaping (String) -> Void, connected: @escaping (String, String) -> Void) {
            self.page = page
            self.report = report
            self.connected = connected
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url == page.url ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            report("Could not open the VNC viewer.")
        }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, message.frameInfo.request.url == page.url,
                  let credentials = message.body as? [String: String] else { return }
            connected(credentials["username"] ?? "", credentials["password"] ?? "")
        }
    }
}
