#if os(macOS)
import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import MessengerCore

struct PeopleView: View {
    @EnvironmentObject var controller: ServerController
    @State private var selection = Set<Member.ID>()
    @State private var status: String?
    @State private var pendingRemoval = Set<Member.ID>()
    @State private var sortOrder = [KeyPathComparator(\Member.name, comparator: .localizedStandard)]

    private var members: [Member] { (controller.snapshot?.members ?? []).sorted(using: sortOrder) }

    private func removalTitle(_ ids: Set<Member.ID>) -> String {
        if ids.count == 1, let m = members.first(where: { ids.contains($0.id) }) { return "Remove \(m.name)?" }
        return "Remove \(ids.count) people?"
    }
    private var channelNames: [String: String] {
        Dictionary(uniqueKeysWithValues: (controller.snapshot?.channels ?? []).map { ($0.id, $0.name) })
    }

    var body: some View {
        VStack(spacing: 0) {
            Table(members, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("App Open") { m in
                    AppOpenStatus(isOpen: controller.openMemberIDs.contains(m.id))
                }
                .width(64)
                TableColumn("Name", value: \.name)
                TableColumn("Admin", value: \.adminSortKey) { m in
                    Text(m.isAdmin ? "Global"
                         : m.adminChannelIDs.compactMap { channelNames[$0] }.sorted().joined(separator: ", "))
                        .foregroundStyle(.secondary)
                        .help(m.isAdmin ? "Admin of every channel" : "Admin of these channels")
                }
                .width(min: 60, ideal: 110)
                TableColumn("Channels", value: \.channelIDs.count) { m in
                    Text(m.channelIDs.compactMap { channelNames[$0] }.sorted().joined(separator: ", "))
                }
                TableColumn("Notifications", value: \.subscriptions.count) { m in
                    NotificationStatus(member: m)
                }
                .width(110)
                TableColumn("Last seen", value: \.lastSeen) { m in
                    Text(m.lastSeen.formatted(.relative(presentation: .named)))
                }
                .width(120)
            }
            .contextMenu(forSelectionType: Member.ID.self) { ids in
                if ids.count > 1 {
                    Button("Remove \(ids.count) People…", role: .destructive) { pendingRemoval = ids }
                } else if let id = ids.first, let m = members.first(where: { $0.id == id }) {
                    Button(m.isAdmin ? "Remove Global Admin" : "Make Global Admin (all channels)") {
                        Task { await controller.setAdmin(m.id, !m.isAdmin) }
                    }
                    Button("Send Test Notification") {
                        Task { status = "\(m.name): " + (await controller.sendTest(to: m.id)) }
                    }
                    Menu("Remove from Channel") {
                        ForEach(m.channelIDs, id: \.self) { cid in
                            Button(channelNames[cid] ?? cid) {
                                Task { await controller.removeMember(m.id, from: cid) }
                            }
                        }
                    }
                    Divider()
                    Button("Remove Person…", role: .destructive) { pendingRemoval = [m.id] }
                }
            }
            .onDeleteCommand { if !selection.isEmpty { pendingRemoval = selection } }
            HStack {
                if let status { Text(status).font(.callout) }
                Spacer()
                if !selection.isEmpty { Text("\(selection.count) selected").foregroundStyle(.secondary) }
                Button("Remove…", role: .destructive) { pendingRemoval = selection }
                    .disabled(selection.isEmpty)
            }
            .padding(8)
        }
        .navigationTitle("People")
        .navigationSubtitle("Shift- or Command-click to select several people. Right-click for options.")
        .confirmationDialog(removalTitle(pendingRemoval),
                            isPresented: Binding(get: { !pendingRemoval.isEmpty }, set: { if !$0 { pendingRemoval = [] } })) {
            Button("Remove", role: .destructive) {
                let ids = pendingRemoval
                Task { await controller.removeMembers(ids) }
                selection.subtract(ids)
                pendingRemoval = []
            }
        } message: {
            Text("They are signed out on all their phones and stop getting notifications. They can join again if they know a channel password.")
        }
    }
}

/// Green dot while the person has the app open on a phone.
struct AppOpenStatus: View {
    let isOpen: Bool
    var body: some View {
        Image(systemName: isOpen ? "circle.fill" : "circle")
            .foregroundStyle(isOpen ? Color.green : Color.secondary)
            .frame(maxWidth: .infinity)
            .accessibilityLabel(isOpen ? "App open" : "App closed")
            .help(isOpen ? "The app is open on their phone right now." : "The app isn't open right now.")
    }
}

/// Green bell when at least one of the person's phones can get notifications, red when none can.
struct NotificationStatus: View {
    let member: Member
    var body: some View {
        let on = !member.subscriptions.isEmpty
        Label {
            Text(on ? (member.subscriptions.count == 1 ? "On" : "On (\(member.subscriptions.count) devices)") : "Off")
        } icon: {
            Image(systemName: on ? "bell.fill" : "bell.slash.fill").foregroundStyle(on ? Color.green : Color.red)
        }
        .help(on ? "Notifications are on." : "Notifications are off, or this phone stopped accepting them.")
    }
}

extension Member {
    /// Sorts admins first when the Admin column is sorted descending.
    var adminSortKey: Int { isAdmin ? 2 : (adminChannelIDs.isEmpty ? 0 : 1) }
}

struct SettingsView: View {
    @EnvironmentObject var controller: ServerController
    @State private var draft = MessengerCore.Settings()  // not SwiftUI.Settings
    @State private var loaded = false
    @State private var saved = false
    @State private var token = ""
    @State private var showWizard = false

    private var domainLooksValid: Bool {
        let d = draft.domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return d.isEmpty || MessengerServer.isValidDomain(d)
    }

    var body: some View {
        Form {
            Section("Phone access (no setup on phones)") {
                Button("Set Up Phone Access…") { showWizard = true }
                TextField("Address for this Mac", text: $draft.domain, prompt: Text("e.g. bell.yourchurch.org"))
                SecureField("Cloudflare API token", text: $token,
                            prompt: Text(controller.hasCloudflareToken ? "Saved. Paste a new one to replace it." : "Paste the token from Cloudflare"))
                Text("With an address on your church's domain, OnSite gets a free trusted certificate from Let's Encrypt and renews it automatically. Phones then open the app with no certificate to install. The address points to this Mac's local network address, so it only works on your Wi-Fi.")
                    .font(.footnote).foregroundStyle(.secondary)
                if !domainLooksValid {
                    Text("Use a full name like bell.yourdomain.org.").foregroundStyle(.red)
                } else if draft.publicDomain != controller.snapshot?.settings.publicDomain || !token.isEmpty {
                    HStack {
                        Text("Not saved yet.").foregroundStyle(.orange)
                        Button("Save and Get Certificate") { save() }
                    }
                }
                if let status = controller.certificateStatus {
                    HStack(spacing: 8) {
                        if controller.certificateBusy { ProgressView().controlSize(.small) }
                        Text(status).textSelection(.enabled)
                    }
                }
                if controller.snapshot?.settings.publicDomain != nil {
                    HStack {
                        Button("Check Certificate Now") { Task { await controller.refreshCertificate() } }
                            .disabled(controller.certificateBusy)
                        if controller.hasCloudflareToken {
                            Button("Remove Saved Token", role: .destructive) { controller.removeCloudflareToken() }
                        }
                    }
                }
            }
            Section("Church") {
                TextField("Name shown in the phone app", text: $draft.organizationName)
                TextField("Name on messages sent from this Mac", text: $draft.adminDisplayName)
                TextField("Contact email for push services", text: $draft.contactEmail,
                          prompt: Text("office@yourchurch.org"))
                Text("Apple and Google require a contact address for push notifications. It is only used if their push service needs to reach you about a problem.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Network") {
                TextField("App port (HTTPS)", value: $draft.httpsPort, format: .number.grouping(.never))
                TextField("Phone setup page port (HTTP)", value: $draft.setupPort, format: .number.grouping(.never))
                Text("Changing ports restarts the server. Phones that already installed the app need the new address. With an address set above, the app port is 443, so the address needs no port number.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Message history") {
                Picker("Delete messages after", selection: $draft.messageRetentionDays) {
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                    Text("1 year").tag(365)
                    Text("Never").tag(0)
                }
                Text("Checked once an hour while the server is running. Deleted messages disappear from phones the next time the app opens.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Data") {
                LabeledText(label: "Data folder", value: controller.dataDirectory.path)
                Button("Show in Finder") { controller.revealDataFolder() }
                Text("This folder holds messages, channel passwords (hashed), and the certificate authority key. Back it up, and keep it private.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                if saved { Text("Saved").foregroundStyle(.secondary) }
                Button("Save") { save() }
                .keyboardShortcut("s")
                .disabled(!(1...65535).contains(draft.httpsPort) || !(1...65535).contains(draft.setupPort)
                          || draft.httpsPort == draft.setupPort || !domainLooksValid || !loaded)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .onAppear {
            if !loaded, let s = controller.snapshot?.settings { draft = s; loaded = true }
        }
        .onReceive(controller.$snapshot) { snap in
            // If Settings opened before the data loaded, fill it in once it arrives.
            if !loaded, let s = snap?.settings { draft = s; loaded = true }
        }
        .onChange(of: draft) { saved = false }
        .sheet(isPresented: $showWizard, onDismiss: {
            // The wizard may have saved a new address.
            if let s = controller.snapshot?.settings { draft = s }
        }) {
            PhoneSetupWizard().environmentObject(controller)
        }
    }

    private func save() {
        Task {
            await controller.saveSettings(draft, cloudflareToken: token)
            token = ""
            if let s = controller.snapshot?.settings { draft = s }
            saved = true
        }
    }
}

enum QRCode {
    static func image(for string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: output.extent.width, height: output.extent.height))
    }
}
#endif
