import SwiftUI

struct H2TAdminFeedback: View {
    @EnvironmentObject var admin: H2TAdminStore
    var body: some View {
        if !admin.errorMessage.isEmpty {
            Section { H2TInlineIssue(message: admin.errorMessage).textSelection(.enabled) }
        }
        if !admin.refreshError.isEmpty {
            Section { Text(admin.refreshError).foregroundStyle(.secondary) }
        }
        if !admin.notice.isEmpty {
            Section { Text(admin.notice).foregroundStyle(.secondary) }
        }
    }
}

struct H2TAdminAccessView: View {
    @EnvironmentObject var admin: H2TAdminStore
    @AppStorage("headscaleControlURL") private var controlURL = H2TConfig.defaultControlURL
    @State private var server = ""
    @State private var key = ""
    @State private var remove = false
    @FocusState private var keyFocused: Bool
    var body: some View {
        List {
            Section {
                TextField("HTTPS management address", text: $server)
                    .h2tInput(url: true)
                SecureField(admin.enabled ? "Replacement administrator API key" : "Administrator API key", text: $key)
                    .h2tInput().focused($keyFocused)
                if admin.busy { ProgressView("Checking administrator access…") }
                Button("Validate and connect") {
                    keyFocused = false
                    Task { if await admin.connect(server: server, key: key) { key = "" } }
                }.disabled(admin.busy || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: { Text("Administrator access") } footer: {
                Text("Use the server's administrator API key, not a device sign-in key. A valid key unlocks Admin and device-management controls. It is saved only in this device’s Keychain.")
            }
            if admin.enabled {
                Section {
                    Label("Administrator access enabled", systemImage: "checkmark.shield.fill")
                    Text(admin.server).font(.footnote).foregroundStyle(.secondary)
                    Button("Remove administrator access", role: .destructive) { remove = true }
                        .disabled(admin.busy)
                }
            }
            H2TAdminFeedback()
        }
        .navigationTitle("Admin access")
        .onAppear { server = admin.server.isEmpty ? controlURL : admin.server }
        .onDisappear { key = "" }
        .confirmationDialog("Remove the saved administrator key?", isPresented: $remove, titleVisibility: .visible) {
            Button("Remove administrator access", role: .destructive) { admin.disconnect() }
        } message: { Text("Management controls will be disabled. This won’t disconnect you or remove your device from Headscale.") }
    }
}

struct H2TAdminDestination: View {
    @EnvironmentObject private var admin: H2TAdminStore

    var body: some View {
        if admin.enabled {
            H2TAdminOverviewView()
        } else {
            List {
                Section {
                    Label("Administrator access is off", systemImage: "person.badge.key")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    NavigationLink("Add administrator access") { H2TAdminAccessView() }
                } footer: {
                    Text("You can use Head to Tail without an administrator key. Add a key only if you manage this Headscale server.")
                }
            }
            .navigationTitle("Admin")
        }
    }
}

struct H2TAdminOverviewView: View {
    @EnvironmentObject var admin: H2TAdminStore
    var body: some View {
        List {
            Section {
                H2TLabelRow("Registered devices", value: String(admin.nodes.count))
                H2TLabelRow("Online", value: String(admin.nodes.filter { $0.online == true }.count))
                H2TLabelRow("Users", value: String(admin.users.count))
                NavigationLink("Approve a device") { H2TApproveDeviceView() }
            }
            Section("Users") {
                ForEach(admin.users) { user in
                    H2TLabelRow(user.title, value: "\(admin.nodes.filter { $0.user?.id == user.id }.count) devices")
                }
            }
            Section {
                Text("Manage registered devices, tags, routes, and expiry from the Devices tab.")
                Text("To approve a new device, use its registration link. This server does not provide a pending-device feed.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Refresh management data") { admin.refresh(force: true) }.disabled(admin.busy)
                NavigationLink("Administrator connection") { H2TAdminAccessView() }
            }
            H2TAdminFeedback()
        }
        .navigationTitle("Admin")
        .refreshable { admin.refresh(force: true) }
        .onAppear { admin.refresh() }
    }
}

struct H2TApproveDeviceView: View {
    @EnvironmentObject var admin: H2TAdminStore
    @AppStorage("headscaleControlURL") private var controlURL = H2TConfig.defaultControlURL
    @State private var request = ""
    @State private var owner = ""
    @State private var confirmation = false
    @State private var problem = ""
    private func authID() throws -> String {
        try H2THeadscaleAdminAPI.registrationID(request,
            allowedServers: [admin.server, controlURL])
    }
    var body: some View {
        List {
            Section {
                h2tAdminTextField("Registration link or request", text: $request)
                    .h2tInput()
                Picker("Owner", selection: $owner) {
                    Text("Choose a user").tag("")
                    ForEach(admin.users.filter { !($0.name ?? "").isEmpty }) { user in Text(user.title).tag(user.name ?? "") }
                }
                Button("Review approval") {
                    do { _ = try authID(); problem = ""; confirmation = true }
                    catch { problem = error.localizedDescription }
                }.disabled(admin.busy || owner.isEmpty || request.isEmpty)
            } footer: {
                Text("Start sign-in on the new device, then paste its Headscale registration link here. Approval gives it access according to your server's policy.")
            }
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            H2TAdminFeedback()
        }
        .navigationTitle("Approve device")
        .onChange(of: admin.notice) { value in
            if value == "Device registration approved." { request = ""; owner = "" }
        }
        .confirmationDialog("Approve this registration?", isPresented: $confirmation, titleVisibility: .visible) {
            Button("Approve device") {
                do {
                    let id = try authID()
                    let selectedOwner = owner
                    admin.perform("Device registration approved.") { try await $0.approveRegistration(authID: id, user: selectedOwner) }
                } catch { problem = error.localizedDescription }
            }
        } message: { Text("Register this request to \(owner). Only approve a request from a device you recognise.") }
    }
}

struct H2TAdminDeviceView: View {
    @EnvironmentObject var admin: H2TAdminStore
    let nodeID: String
    let currentIPs: [String]
    @State private var rename = ""
    @State private var tags = ""
    @State private var selectedRoutes = Set<String>()
    @State private var action = ""
    @State private var confirm = false
    @State private var loaded = false
    private var node: H2TAdminNode? { admin.nodes.first { $0.id == nodeID } }
    private var thisDevice: Bool { !Set(node?.ipAddresses ?? []).isDisjoint(with: Set(currentIPs)) }
    private func dateText(_ raw: String) -> String {
        if raw.hasPrefix("0001-") { return "Never" }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = parser.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
        return date?.formatted(date: .abbreviated, time: .shortened) ?? raw
    }
    private func review(_ name: String) { action = name; confirm = true }
    private func perform() {
        let id = nodeID
        switch action {
        case "Rename":
            let value = rename.trimmingCharacters(in: .whitespacesAndNewlines)
            admin.perform("Device renamed.") { try await $0.rename(id, to: value) }
        case "Save tags":
            let values = tags.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
            admin.perform("Device tags updated.") { try await $0.setTags(id, tags: values) }
        case "Save route approvals":
            let values = selectedRoutes.sorted()
            admin.perform("Route approvals updated.") { try await $0.approveRoutes(id, routes: values) }
        case "Expire device": admin.perform("Device expired. It must sign in again.") { try await $0.expire(id) }
        case "Delete device": admin.perform("Device removed from Headscale.") { try await $0.delete(id) }
        default: break
        }
    }
    var body: some View {
        List {
            if let node {
                Section("Device") {
                    H2TLabelRow("Name", value: node.title)
                    H2TLabelRow("Owner", value: node.user?.title ?? "Tagged device")
                    H2TLabelRow("Status", value: node.online == true ? "Online" : "Offline")
                    ForEach(node.ipAddresses ?? [], id: \.self) { Text($0).font(.footnote.monospaced()).textSelection(.enabled) }
                    if thisDevice { Label("This iPhone's VPN identity", systemImage: "iphone") }
                    if let seen = node.lastSeen { H2TLabelRow("Last seen", value: dateText(seen)) }
                    if let expiry = node.expiry { H2TLabelRow("Expiry", value: dateText(expiry)) }
                }
                Section("Rename") {
                    TextField("Device hostname", text: $rename).h2tInput()
                    Button("Rename device") { review("Rename") }.disabled(admin.busy || rename.isEmpty)
                }
                Section {
                    h2tAdminTextField("tag:example, tag:another", text: $tags)
                        .h2tInput()
                    Button("Save tags") { review("Save tags") }.disabled(admin.busy)
                } header: { Text("Tags") } footer: { Text("Use at least one tag permitted by the server policy. Adding tags converts a user-owned device into a tagged device; this server cannot convert it back or remove all tags.") }
                Section {
                    let choices = Set((node.availableRoutes ?? []) + (node.approvedRoutes ?? [])).sorted()
                    if choices.isEmpty { Text("This device is not advertising routes.").foregroundStyle(.secondary) }
                    ForEach(choices, id: \.self) { route in
                        Toggle(route, isOn: Binding(get: { selectedRoutes.contains(route) }, set: { value in
                            if value { selectedRoutes.insert(route) } else { selectedRoutes.remove(route) }
                        })).disabled(admin.busy)
                    }
                    if !choices.isEmpty { Button("Save route approvals") { review("Save route approvals") }.disabled(admin.busy) }
                } header: { Text("Route approvals") } footer: { Text("Default routes (0.0.0.0/0 and ::/0) enable exit-node use. Other routes grant access to the advertised networks.") }
                Section {
                    Button("Expire device", role: .destructive) { review("Expire device") }.disabled(admin.busy)
                    Button("Delete device", role: .destructive) { review("Delete device") }.disabled(admin.busy)
                } footer: { Text(thisDevice ? "Changing or removing this identity can disconnect this iPhone from your private network." : "Expiry requires the device to sign in again. Deletion removes its Headscale registration.") }
            } else { Text("This device is no longer in the management list.") }
            H2TAdminFeedback()
        }
        .navigationTitle(node?.title ?? "Manage device")
        .onAppear {
            if !loaded, let node {
                rename = node.title
                tags = (node.tags ?? []).joined(separator: ", ")
                selectedRoutes = Set(node.approvedRoutes ?? [])
                loaded = true
            }
        }
        .alert("Management action failed", isPresented: Binding(
            get: { !admin.errorMessage.isEmpty },
            set: { if !$0 { admin.errorMessage = "" } })) {
                Button("OK") { admin.errorMessage = "" }
            } message: { Text(admin.errorMessage) }
        .confirmationDialog("\(action) · \(node?.title ?? "device")?", isPresented: $confirm, titleVisibility: .visible) {
            Button(action, role: action == "Delete device" || action == "Expire device" ? .destructive : nil) { perform() }
        } message: {
            Text(action == "Delete device" ? "This removes the registration and cannot be undone. The device must register again." : action == "Save tags" ? "Setting tags can change network access and converts a user-owned device into a tagged device. This server cannot reverse that conversion or remove all tags." : action == "Expire device" ? "The device will be disconnected when its expiry is applied and must sign in again." : action == "Rename" ? "Change the device's Headscale display and DNS name?" : "Apply the selected route approvals? These routes can change which networks are reachable through this device.")
        }
    }
}

struct H2TManagedDevicesView: View {
    @EnvironmentObject var admin: H2TAdminStore
    @ObservedObject var vpn: H2TVPNController
    @State private var search = ""
    private var filtered: [H2TAdminNode] {
        admin.nodes.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || ($0.ipAddresses ?? []).contains(where: { $0.contains(search) }) || ($0.user?.title.localizedCaseInsensitiveContains(search) ?? false) }
    }
    var body: some View {
        List {
            Section {
                H2TLabelRow("Registered", value: String(admin.nodes.count))
                H2TLabelRow("Online", value: String(admin.nodes.filter { $0.online == true }.count))
            }
            Section("Devices") {
                ForEach(filtered) { node in
                    NavigationLink {
                        if let peer = vpn.devices.first(where: { !Set($0.ips).isDisjoint(with: Set(node.ipAddresses ?? [])) }) {
                            H2TPeerDetailView(vpn: vpn, device: peer)
                        } else { H2TAdminDeviceView(nodeID: node.id, currentIPs: [vpn.connectedIP]) }
                    } label: {
                        let peer = vpn.devices.first { !Set($0.ips).isDisjoint(with: Set(node.ipAddresses ?? [])) }
                        HStack(spacing: 12) {
                            Image(systemName: peer?.symbol ?? "desktopcomputer")
                                .font(.title3)
                                .accessibilityHidden(true)
                                .foregroundStyle(H2TStyle.mint)
                                .frame(width: 34, height: 34)
                                .background(H2TStyle.mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(node.title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                                Text(node.ipAddresses?.first ?? "No address").font(.subheadline.monospaced())
                                Text(node.user?.title ?? "Tagged device").font(.caption)
                                let status = node.online.map { $0 ? "Online" : "Offline" } ?? "Status unknown"
                                HStack(spacing: 6) {
                                    Image(systemName: node.online == true ? "circle.fill" : "circle")
                                        .imageScale(.small).accessibilityHidden(true)
                                    Text(status)
                                }
                                .font(.caption)
                                .foregroundStyle(node.online == true ? H2TStyle.mint : .secondary)
                            }.foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }.padding(.vertical, 4)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            H2TAdminFeedback()
        }
        .navigationTitle("Devices")
        .h2tSearchable(text: $search, prompt: "Search registered devices")
        .refreshable { admin.refresh(force: true); vpn.refreshDevices() }
        .onAppear { admin.refresh() }
    }
}


@ViewBuilder
private func h2tAdminTextField(_ title: String, text: Binding<String>) -> some View {
    if #available(iOS 16, macOS 13, *) {
        TextField(title, text: text, axis: .vertical)
    } else {
        TextField(title, text: text)
    }
}
