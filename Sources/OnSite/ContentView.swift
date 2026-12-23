#if os(macOS)
import SwiftUI
import AppKit
import MessengerCore

enum SidebarItem: Hashable {
    case status
    case channel(String)
    case people
    case settings
}

struct ContentView: View {
    @EnvironmentObject var controller: ServerController
    @State private var selection: SidebarItem? = .status
    @State private var showingNewChannel = false

    private func memberCount(_ channelID: String) -> Int {
        controller.snapshot?.members.filter { $0.channelIDs.contains(channelID) }.count ?? 0
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section {
                    Label("Server", systemImage: controller.isRunning ? "dot.radiowaves.left.and.right" : "pause.circle")
                        .tag(SidebarItem.status)
                    Label("People", systemImage: "person.2").tag(SidebarItem.people)
                    Label("Settings", systemImage: "gearshape").tag(SidebarItem.settings)
                }
                Section("Channels") {
                    ForEach(controller.snapshot?.channels ?? []) { channel in
                        let count = memberCount(channel.id)
                        Label(channel.name, systemImage: channel.announcementsOnly ? "megaphone" : "number")
                            .badge(Text(channel.isOpen ? "Open · \(count)" : "\(count)"))
                            .help("\(count) \(count == 1 ? "person" : "people") in this channel")
                            .tag(SidebarItem.channel(channel.id))
                    }
                    Button {
                        showingNewChannel = true
                    } label: {
                        Label("New Channel…", systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { SidebarLogo() }
            .navigationSplitViewColumnWidth(min: 190, ideal: 220)
        } detail: {
            switch selection {
            case .channel(let id):
                if let channel = controller.snapshot?.channels.first(where: { $0.id == id }) {
                    ChannelView(channel: channel).id(channel.id)
                } else {
                    Text("Select a channel").foregroundStyle(.secondary)
                }
            case .people:
                PeopleView()
            case .settings:
                SettingsView()
            default:
                StatusView()
            }
        }
        .sheet(isPresented: $showingNewChannel) {
            ChannelEditor(existing: nil) { newID in
                if let newID { selection = .channel(newID) }
            }
            .environmentObject(controller)
        }
    }
}

/// App icon and name in the lower left of the sidebar.
struct SidebarLogo: View {
    private var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "OnSite"
    }

    var body: some View {
        HStack(spacing: 9) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 34, height: 34)
            Text(appName)
                .font(.system(size: 15, weight: .bold))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(appName)
    }
}

// MARK: - Server status

struct StatusView: View {
    @EnvironmentObject var controller: ServerController
    @State private var showWizard = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    Circle().fill(controller.isRunning ? Color.green : (controller.isStarting ? Color.orange : Color.red))
                        .frame(width: 12, height: 12)
                    Text(controller.isRunning ? "Server is running" : (controller.isStarting ? "Starting…" : "Server is stopped"))
                        .font(.title2.bold())
                    Spacer()
                    if controller.isRunning {
                        Button("Stop") { Task { await controller.stop() } }
                    } else {
                        Button("Start") { controller.start() }.disabled(controller.isStarting)
                    }
                }

                if let error = controller.lastError {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }

                if controller.snapshot?.settings.contactEmail.contains("@") != true {
                    GroupBox {
                        Text("Add a contact email in Settings. Apple and Google require one for push notifications. It is only used if their push service needs to reach you.")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                let usingDomain = controller.snapshot?.settings.publicDomain != nil
                if !usingDomain && controller.snapshot != nil {
                    GroupBox {
                        HStack {
                            Text("Phones currently need a security certificate installed. Set up phone access once and they won't.")
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button("Set Up Phone Access…") { showWizard = true }
                        }
                        .padding(4)
                    }
                }
                if usingDomain, let status = controller.certificateStatus {
                    GroupBox("Trusted certificate") {
                        Text(status).frame(maxWidth: .infinity, alignment: .leading).padding(4)
                    }
                }

                if let a = controller.addresses {
                    GroupBox("Set up a phone") {
                        HStack(alignment: .top, spacing: 20) {
                            if let qr = QRCode.image(for: a.setupURL) {
                                Image(nsImage: qr).interpolation(.none).resizable().frame(width: 180, height: 180)
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text(usingDomain
                                     ? "Have people scan this code with their phone camera while on the church Wi-Fi. It opens OnSite. On iPhone, tap Share › Add to Home Screen, then open it from the Home Screen to turn on notifications."
                                     : "Have people scan this code with their phone camera while on the church Wi-Fi. The page walks them through installing the security certificate and the app.")
                                    .fixedSize(horizontal: false, vertical: true)
                                if !usingDomain { LabeledText(label: "Setup page", value: a.setupURL) }
                                LabeledText(label: "App address", value: a.appURL)
                                if !a.alternateAppURLs.isEmpty {
                                    LabeledText(label: "Also reachable at", value: a.alternateAppURLs.joined(separator: "\n"))
                                }
                            }
                        }
                        .padding(6)
                    }
                }

                if !usingDomain, let fp = controller.fingerprint {
                    GroupBox("Certificate fingerprint (SHA-256)") {
                        Text(fp).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(4)
                    }
                }

                if let s = controller.snapshot {
                    GroupBox("Overview") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(s.channels.count) channel(s), \(s.members.count) people")
                            Text("\(s.members.reduce(0) { $0 + $1.subscriptions.count }) phone(s) with notifications on")
                            Text("\(controller.liveConnections) app(s) open right now")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(4)
                    }
                }

                Text("Tip: give this Mac a fixed IP address (a DHCP reservation on your router) so phones can always find it.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
        }
        .navigationTitle("Server")
        .sheet(isPresented: $showWizard) {
            PhoneSetupWizard().environmentObject(controller)
        }
    }
}

struct LabeledText: View {
    let label: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.body, design: .monospaced)).textSelection(.enabled)
        }
    }
}
#endif
