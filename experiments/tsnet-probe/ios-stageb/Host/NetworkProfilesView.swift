import SwiftUI

struct H2TProfileUIError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private extension H2TNetworkProfile {
    var matchDescription: String {
        switch match {
        case .wifi: return ssids.joined(separator: ", ")
        case .otherWiFi: return "Other Wi-Fi networks"
        case .cellular: return "Mobile data"
        case .fallback: return "All other networks"
        }
    }
}

@MainActor private func routeTitle(_ id: String?, vpn: H2TVPNController, admin: H2TAdminStore) -> String {
    guard let id else { return "Split tunnel" }
    guard !id.isEmpty else { return "First available exit node" }
    guard let peer = vpn.devices.first(where: { $0.id == id }) else { return "Exit node \(id)" }
    return "Via " + (admin.node(for: peer.ips)?.title ?? peer.title)
}

@MainActor private func statusTitle(_ vpn: H2TVPNController) -> String {
    if vpn.connectionPaused { return "Connection paused" }
    if !vpn.running { return "VPN disconnected" }
    return vpn.appliedProfile.isEmpty ? "Checking network profile" : vpn.appliedProfile
}

@MainActor
struct H2TProfileSummary: View {
    @ObservedObject var vpn: H2TVPNController
    @EnvironmentObject var admin: H2TAdminStore
    @State private var confirmSplit = false
    @State private var temporarySplit = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            NavigationLink {
                H2TNetworkProfilesView(vpn: vpn)
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "list.bullet.rectangle").foregroundStyle(H2TStyle.mint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(statusTitle(vpn)).font(.headline)
                        if vpn.running && !vpn.appliedProfileRevision.isEmpty {
                            Text([vpn.profileReason, routeTitle(vpn.exitNodeID.isEmpty ? nil : vpn.exitNodeID,
                                 vpn: vpn, admin: admin)].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if !vpn.profileStatus.isEmpty { Text(vpn.profileStatus).font(.footnote).foregroundStyle(.orange) }
            if !vpn.connectionPaused && (vpn.recoveryExitUnavailable || vpn.profileExitUnavailable) {
                if vpn.running && !vpn.profileNetwork.isEmpty {
                    Button("Use split tunnel until the network changes") { temporarySplit = true; confirmSplit = true }
                        .font(.footnote)
                } else if !vpn.running {
                    Button("Choose split tunnel for the next connection") { temporarySplit = false; confirmSplit = true }
                        .font(.footnote)
                }
            }
            if vpn.profileDocument?.override != nil {
                Button("Resume automatic profiles") { vpn.resumeNetworkProfiles() }
                    .font(.footnote)
            }
            if !vpn.profileError.isEmpty { Text(vpn.profileError).font(.footnote).foregroundStyle(.orange) }
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .confirmationDialog(temporarySplit ? "Send internet traffic directly on this network?" : "Use split tunnel until you resume automatic profiles?", isPresented: $confirmSplit, titleVisibility: .visible) {
            Button(temporarySplit ? "Until the network changes" : "Use split tunnel until I switch back") {
                vpn.overrideRoute(.init(), temporarily: temporarySplit)
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

private enum H2TProfileSheet: Identifiable {
    case add, override
    var id: String { switch self { case .add: return "add"; case .override: return "override" } }
}

@MainActor
struct H2TNetworkProfilesView: View {
    @ObservedObject var vpn: H2TVPNController
    @EnvironmentObject var admin: H2TAdminStore
    @State private var sheet: H2TProfileSheet?

    var body: some View {
        List {
            Section("Current routing") {
                H2TLabelRow("Profile", value: statusTitle(vpn))
                if vpn.running && !vpn.appliedProfileRevision.isEmpty {
                    H2TLabelRow("Applied route", value: routeTitle(vpn.exitNodeID.isEmpty ? nil : vpn.exitNodeID, vpn: vpn, admin: admin))
                    if !vpn.profileReason.isEmpty { Text(vpn.profileReason).font(.footnote).foregroundStyle(.secondary) }
                }
                if let override = vpn.profileDocument?.override {
                    H2TLabelRow("Override", value: routeTitle(override.route.exitID, vpn: vpn, admin: admin))
                    Text(override.networkKey == nil ? "Until you resume automatic profiles." : "Until the current network changes.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Resume automatic profiles") { vpn.resumeNetworkProfiles() }
                }
                Button("Choose a route override") { sheet = .override }
                    .disabled(vpn.profileDocument == nil)
                #if os(macOS)
                Button("Allow Wi-Fi name access") { vpn.requestWiFiAccess() }
                #endif
                if !vpn.profileStatus.isEmpty {
                    Text(vpn.profileStatus).foregroundStyle(.orange)
                    if !vpn.running {
                        Text("Choose a route override or edit the profile, then tap Connect on Home.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let document = vpn.profileDocument, vpn.running,
                   document.revision.uuidString != vpn.appliedProfileRevision && vpn.profileStatus.isEmpty {
                    Text(vpn.appliedProfileRevision.isEmpty
                         ? "Waiting for the first profile. If you just updated the app, reconnect once to load the new VPN extension."
                         : "Waiting for the VPN to apply your settings.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("Network profiles") {
                ForEach(vpn.profileDocument?.profiles ?? [], id: \.id) { profile in
                    NavigationLink {
                        H2TProfileEditor(vpn: vpn, original: profile)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.name).font(.headline)
                            Text(profile.matchDescription).font(.subheadline).foregroundStyle(.secondary)
                            Text(routeTitle(profile.route.exitID, vpn: vpn, admin: admin)).font(.footnote)
                        }
                    }
                }
                Button { sheet = .add } label: { Label("Add profile", systemImage: "plus") }
                    .disabled(vpn.profileDocument == nil)
            }
            if !vpn.profileError.isEmpty {
                Section { Text(vpn.profileError).foregroundStyle(.orange) }
            }
        }
        .navigationTitle("Profiles")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(item: $sheet) { mode in
            H2TNavigation {
                switch mode {
                case .add: H2TProfileEditor(vpn: vpn, original: nil)
                case .override: H2TOverrideEditor(vpn: vpn)
                }
            }
            #if os(macOS)
            .frame(minWidth: 440, minHeight: 420)
            #endif
            .environmentObject(admin)
        }
    }
}

private enum H2TRouteChoice: String { case split, automatic, pinned }

@MainActor
private struct H2TRouteEditor: View {
    @Binding var route: H2TProfileRoute
    @ObservedObject var vpn: H2TVPNController
    @EnvironmentObject var admin: H2TAdminStore
    @State private var lastPinned = ""
    private var exits: [H2TDevice] { vpn.devices.filter { $0.exitNodeOption && !$0.selfDevice } }
    private var knownExitID: String? {
        if !lastPinned.isEmpty { return lastPinned }
        return exits.first?.id
    }

    var body: some View {
        Section("Route") {
            Picker("Internet route", selection: Binding(
                get: { route.exitID == nil ? H2TRouteChoice.split : (route.exitID == "" ? .automatic : .pinned) },
                set: { choice in
                    if let id = route.exitID, !id.isEmpty { lastPinned = id }
                    route.legacyFallback = false
                    switch choice {
                    case .split: route.exitID = nil
                    case .automatic: route.exitID = ""
                    case .pinned: route.exitID = knownExitID ?? ""
                    }
                })) {
                Text("Split tunnel").tag(H2TRouteChoice.split)
                Text("First available exit node").tag(H2TRouteChoice.automatic)
                if knownExitID != nil || route.exitID?.isEmpty == false {
                    Text("Specific exit node").tag(H2TRouteChoice.pinned)
                }
            }
            if let selected = route.exitID, !selected.isEmpty {
                Picker("Exit node", selection: Binding(
                    get: { selected }, set: { route.exitID = $0; route.legacyFallback = false; lastPinned = $0 })) {
                    if !exits.contains(where: { $0.id == selected }) { Text("Saved exit node · \(selected)").tag(selected) }
                    ForEach(exits) { device in Text(admin.node(for: device.ips)?.title ?? device.title).tag(device.id) }
                }
                if route.legacyFallback {
                    Text("Your previous settings allow another exit if this node is no longer offered.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Require this exit node") { route.legacyFallback = false }
                }
            }
            if route.exitID == nil {
                Toggle("Use network DNS", isOn: $route.networkDNS)
                Text(route.networkDNS ? "Local DNS is used for this profile. Reach tailnet devices by IP address." : "Headscale DNS resolves private names. Other DNS stays with this network.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                #if os(macOS)
                Toggle("Allow local network access", isOn: $route.allowLAN)
                #else
                if #available(iOS 27, *) {
                    Toggle("Allow local network access", isOn: $route.allowLAN)
                }
                Text("The exit node carries IPv4 internet traffic. IPv6 uses the device’s normal connection.")
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
            }
        }
        .pickerStyle(.menu)
    }
}

@MainActor
private struct H2TOverrideEditor: View {
    @ObservedObject var vpn: H2TVPNController
    @Environment(\.dismiss) private var dismiss
    @State private var route: H2TProfileRoute
    @State private var temporary: Bool
    @State private var confirm = false

    init(vpn: H2TVPNController) {
        self.vpn = vpn
        _temporary = State(initialValue: vpn.running && !vpn.profileNetwork.isEmpty)
        let matched = vpn.profileDocument?.profiles.first(where: { $0.name == vpn.appliedProfile })
        let saved = vpn.profileDocument?.override?.route ?? matched?.route ?? .init(exitID: vpn.exitNodeID.isEmpty ? nil : vpn.exitNodeID)
        _route = State(initialValue: saved)
    }

    var body: some View {
        Form {
            H2TRouteEditor(route: $route, vpn: vpn)
            Section("Use this route") {
                Picker("Duration", selection: $temporary) {
                    Text("Until network changes").tag(true).disabled(!vpn.running || vpn.profileNetwork.isEmpty)
                    Text("Until I switch back").tag(false)
                }
            }
            Button("Apply override") { confirm = true }
                .disabled(temporary && (!vpn.running || vpn.profileNetwork.isEmpty))
            if !vpn.profileError.isEmpty { Text(vpn.profileError).foregroundStyle(.orange) }
        }
        .navigationTitle("Route override")
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .confirmationDialog("Apply this route?", isPresented: $confirm, titleVisibility: .visible) {
            Button(temporary ? "Apply until network changes" : "Apply until I switch back") {
                if vpn.overrideRoute(route, temporarily: temporary) { dismiss() }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

@MainActor
private struct H2TProfileEditor: View {
    @ObservedObject var vpn: H2TVPNController
    let original: H2TNetworkProfile?
    @Environment(\.dismiss) private var dismiss
    @State private var draft: H2TNetworkProfile
    @State private var ssid = ""
    @State private var confirmDelete = false
    @State private var confirmApply = false
    @State private var inputError = ""

    init(vpn: H2TVPNController, original: H2TNetworkProfile?) {
        self.vpn = vpn
        self.original = original
        _draft = State(initialValue: original ?? H2TNetworkProfile(name: "", match: .wifi))
    }

    private func addSSID() {
        guard !ssid.isEmpty else { return }
        guard ssid.utf8.count <= 32 else { inputError = "A Wi-Fi name can contain up to 32 bytes."; return }
        guard !draft.ssids.contains(ssid) else { inputError = "That Wi-Fi name is already listed."; return }
        draft.ssids.append(ssid)
        ssid = ""
        inputError = ""
    }

    var body: some View {
        Form {
            Section("Profile") {
                TextField("Name", text: $draft.name)
                if original?.match == .fallback {
                    H2TLabelRow("Match", value: "All other networks")
                } else {
                    Picker("Match", selection: $draft.match) {
                        Text("Named Wi-Fi").tag(H2TProfileMatch.wifi)
                        Text("Other Wi-Fi").tag(H2TProfileMatch.otherWiFi)
                        #if os(iOS)
                    Text("Mobile data").tag(H2TProfileMatch.cellular)
                    #endif
                    }
                }
                if draft.match == .wifi {
                    ForEach(draft.ssids, id: \.self) { network in
                        HStack {
                            Label(network, systemImage: "wifi")
                            Spacer()
                            Button(role: .destructive) { draft.ssids.removeAll { $0 == network } } label: {
                                Image(systemName: "minus.circle")
                            }.buttonStyle(.borderless).accessibilityLabel("Remove \(network)")
                        }
                    }
                    HStack {
                        TextField("Exact Wi-Fi name", text: $ssid).h2tInput().onSubmit(addSSID)
                        Button("Add", action: addSSID).disabled(ssid.isEmpty)
                    }
                    if vpn.running && !vpn.observedSSID.isEmpty && !draft.ssids.contains(vpn.observedSSID) {
                        Button("Add current Wi-Fi · \(vpn.observedSSID)") { draft.ssids.append(vpn.observedSSID) }
                    }
                }
            }
            H2TRouteEditor(route: $draft.route, vpn: vpn)
            if let original {
                Section {
                    Button("Use this profile now") { confirmApply = true }
                        .disabled(draft != original || !ssid.isEmpty)
                    if original.match != .fallback {
                        Button("Delete profile", role: .destructive) { confirmDelete = true }
                    }
                }
            }
            if !inputError.isEmpty || !vpn.profileError.isEmpty {
                Text(inputError.isEmpty ? vpn.profileError : inputError).foregroundStyle(.orange)
            }
        }
        .navigationTitle(original == nil ? "Add profile" : "Edit profile")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    if draft.match == .wifi && !ssid.isEmpty { addSSID(); if !inputError.isEmpty { return } }
                    var profile = draft
                    profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if profile.match != .wifi { profile.ssids = [] }
                    if vpn.saveNetworkProfile(profile, original: original) { dismiss() }
                }
                .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            ToolbarItem(placement: .cancellationAction) {
                if original == nil { Button("Cancel") { dismiss() } }
            }
        }
        .confirmationDialog("Delete this network profile?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete profile", role: .destructive) {
                if let original, vpn.deleteNetworkProfile(original) { dismiss() }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Use this profile’s route?", isPresented: $confirmApply, titleVisibility: .visible) {
            if vpn.running && !vpn.profileNetwork.isEmpty {
                Button("Until the network changes") {
                    if let original, vpn.applyNetworkProfile(id: original.id, temporarily: true) { dismiss() }
                }
            }
            Button("Until I switch back") {
                if let original, vpn.applyNetworkProfile(id: original.id) { dismiss() }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}
