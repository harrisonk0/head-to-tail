import SwiftUI
import SwiftTerm
import UIKit

struct LiteTerminal: View {
    @EnvironmentObject private var presets: LitePresets
    @ObservedObject var vpn: H2TVPNController
    @State private var connection: LiteConnection
    @State private var sessionID: UInt64 = 0
    @State private var activePreset: LitePreset?
    @State private var generation = UUID()
    @State private var busy = false
    @State private var error = ""
    @State private var pendingRequest: LiteRequest?
    @State private var fingerprint = ""
    @State private var showingTrust = false

    init(vpn: H2TVPNController, host: String = "", preset: LitePreset? = nil) {
        self.vpn = vpn
        _connection = State(initialValue: preset?.details ?? LiteConnection(host: host))
    }

    var body: some View {
        Group {
            if sessionID > 0 {
                VStack(spacing: 0) {
                    LiteSwiftTerminal(sessionID: sessionID) { error = $0 }.id(sessionID)
                    if !error.isEmpty { H2TInlineIssue(message: error).padding(12) }
                }
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) { Button("Close", action: disconnect) }
                        if let activePreset {
                            ToolbarItem(placement: .navigationBarTrailing) { LiteSaveService(preset: activePreset) }
                        }
                    }
            } else {
                Form {
                    Section("SSH server") {
                        LiteConnectionFields(connection: $connection, smb: false).disabled(busy || showingTrust)
                        if busy {
                            ProgressView("Connecting to SSH…")
                            Button("Cancel", role: .cancel, action: disconnect)
                        } else {
                            Button("Open terminal") {
                                if let request = connection.request("ssh") { connect(request) }
                            }.disabled(!vpn.running || showingTrust || connection.request("ssh") == nil)
                        }
                    }
                    if !vpn.running { Text("Connect to Headscale to open a terminal.") }
                    if !error.isEmpty { H2TInlineIssue(message: error) }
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
        let selected = LitePreset(tool: .ssh, scope: vpn.connectionScope, details: connection)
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
                activePreset = selected
                presets.remember(selected)
                sessionID = result.id
            } else { error = result.error }
        }
    }

    private func disconnect() {
        generation = UUID()
        busy = false
        let old = sessionID
        sessionID = 0
        activePreset = nil
        if old > 0 { Task { _ = await LiteBridge.command(.init(action: "sshClose", id: old)) } }
    }
}

private struct LiteSwiftTerminal: UIViewRepresentable {
    let sessionID: UInt64
    let report: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(id: sessionID, report: report) }
    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.terminalDelegate = context.coordinator
        context.coordinator.start(view)
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {}

    static func dismantleUIView(_ view: TerminalView, coordinator: Coordinator) {
        coordinator.reader?.cancel()
        view.terminalDelegate = nil
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        private let id: UInt64
        private let report: (String) -> Void
        private let input = DispatchQueue(label: "dev.headtotail.lite.terminal")
        var reader: Task<Void, Never>?

        init(id: UInt64, report: @escaping (String) -> Void) {
            self.id = id
            self.report = report
        }

        func start(_ view: TerminalView) {
            reader = Task { @MainActor [weak view, id, report] in
                while !Task.isCancelled, let view {
                    let chunk = await LiteBridge.command(.init(action: "sshRead", id: id))
                    guard !Task.isCancelled else { return }
                    if let data = Data(base64Encoded: chunk.output), !data.isEmpty {
                        view.feed(byteArray: Array(data)[...])
                    }
                    if chunk.ended || !chunk.error.isEmpty {
                        view.feed(text: "\r\n[Session ended]\r\n")
                        if !chunk.error.isEmpty { report(chunk.error) }
                        return
                    }
                    try? await Task.sleep(nanoseconds: 80_000_000)
                }
            }
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let bytes = Data(data)
            input.async { [id] in LiteBridge.input(bytes, id: id) }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            Task { _ = await LiteBridge.command(.init(action: "sshResize", id: id, width: newCols, height: newRows)) }
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
