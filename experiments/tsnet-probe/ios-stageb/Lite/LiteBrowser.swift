import Network
import SwiftUI
import WebKit

struct LiteBrowser: View {
    @ObservedObject var vpn: H2TVPNController
    @State private var address: String
    @FocusState private var addressFocused: Bool
    @State private var route = "tailnet"
    @State private var page: BrowserPage?
    @State private var error = ""
    @State private var loading = false
    @State private var generation = UUID()
    @State private var started = false
    @State private var navigation = BrowserNavigation()
    private let initialURL: String

    init(vpn: H2TVPNController, url: String = "") {
        self.vpn = vpn
        self.initialURL = url
        _address = State(initialValue: url)
    }

    private var exitNodes: [H2TDevice] { vpn.devices.filter { $0.exitNodeOption && $0.online } }

    var body: some View {
        Group { browser }
            .navigationTitle("Browser")
            .navigationBarTitleDisplayMode(.inline)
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
            VStack(spacing: 8) {
                HStack {
                    TextField("Address", text: $address).h2tInput(url: true).onSubmit { open() }
                        .textFieldStyle(.roundedBorder).submitLabel(.go).focused($addressFocused)
                    Button("Go") { open() }.disabled(loading || address.isEmpty)
                }
                HStack {
                    Picker("Route", selection: $route) {
                        Text("Direct").tag("direct")
                        Text("Tailnet").tag("tailnet")
                        ForEach(exitNodes) { Text("Exit · " + $0.title).tag($0.id) }
                        if route != "direct", route != "tailnet", !exitNodes.contains(where: { $0.id == route }) {
                            Text("Exit unavailable").tag(route)
                        }
                    }.pickerStyle(.menu).fixedSize(horizontal: true, vertical: false).disabled(loading)
                    Spacer()
                    Button { navigation.back() } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("Back")
                    Button { navigation.forward() } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel("Forward")
                    Button { navigation.reload() } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("Reload")
                }
            }.padding(.horizontal).padding(.vertical, 5)
            if !error.isEmpty { Text(error).font(.footnote).foregroundStyle(.orange).padding(.horizontal) }
            if let page {
                LiteWebView(page: page, navigation: navigation, report: { message in
                    if self.page?.id == page.id { error = message }
                }, updateAddress: { url in
                    if self.page?.id == page.id, !addressFocused { address = url }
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
    @ObservedObject var vpn: H2TVPNController
    var initialHost = ""
    @State private var host = ""
    @State private var port = ""
    @State private var user = ""
    @State private var password = ""
    @State private var error = ""
    @State private var page: VNCPage?
    @State private var busy = false
    @State private var generation = UUID()

    var body: some View {
        Group {
            if let page {
                VNCWebView(page: page) { error = $0 }
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) { Button("Close", action: stop) }
                    }
            } else {
                Form {
                    Section("VNC") {
                        TextField("Server", text: $host).h2tInput()
                        TextField("Port (5900)", text: $port).keyboardType(.numberPad)
                        TextField("Username (if required)", text: $user).h2tInput()
                        SecureField("Password (if required)", text: $password)
                        Button(busy ? "Connecting…" : "Connect to VNC", action: connect)
                            .disabled(busy || !vpn.running || host.isEmpty)
                    }
                    Section("RDP") {
                        NavigationLink("Open Windows Remote Desktop") { LiteRDP(vpn: vpn, host: host) }
                    }
                }
            }
            if !error.isEmpty { Text(error).font(.footnote).foregroundStyle(.orange) }
        }
        .navigationTitle("Remote desktop")
        .onAppear { if host.isEmpty { host = initialHost } }
        .onDisappear(perform: stop)
        .onChange(of: vpn.running) { if !$0 { stop() } }
    }

    private func stop() {
        generation = UUID()
        busy = false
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
              let resources = Bundle.main.resourceURL?.appendingPathComponent("Terminal/VNC") else {
            error = "Enter a VNC hostname or IP and a valid port."
            return
        }
        let endpoint = (address.contains(":") ? "[\(address)]" : address) + ":\(number)"
        let token = generation
        let credentials = (user, password)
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
                page = VNCPage(port: result.port, secret: result.password, user: credentials.0, password: credentials.1)
            } else { error = result.error }
        }
    }
}

private struct VNCPage {
    let port: UInt16
    let secret: String
    let user: String
    let password: String
    var url: URL { URL(string: "http://127.0.0.1:\(port)/\(secret)/index.html")! }
}

private struct VNCWebView: UIViewRepresentable {
    let page: VNCPage
    let report: (String) -> Void
    func makeCoordinator() -> Delegate { Delegate(page: page, report: report) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: page.url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    final class Delegate: NSObject, WKNavigationDelegate {
        let page: VNCPage
        let report: (String) -> Void
        init(page: VNCPage, report: @escaping (String) -> Void) { self.page = page; self.report = report }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url == page.url ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard webView.url == page.url else { return }
            Task {
                do {
                    _ = try await webView.callAsyncJavaScript("await startDesktop(user, password)",
                        arguments: ["user": page.user, "password": page.password], contentWorld: .page)
                } catch { report("Could not start the VNC viewer.") }
            }
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            report("Could not open the VNC viewer.")
        }
    }
}
