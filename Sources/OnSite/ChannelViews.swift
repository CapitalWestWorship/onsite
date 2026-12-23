#if os(macOS)
import SwiftUI
import AppKit
import MessengerCore

struct ChannelView: View {
    @EnvironmentObject var controller: ServerController
    let channel: Channel
    @State private var messages: [Message] = []
    @State private var draft = ""
    @State private var sending = false
    @State private var error: String?
    @State private var showingEditor = false
    @State private var confirmingDelete = false
    @State private var confirmingClear = false
    @State private var showingInvite = false
    @State private var pane: Pane = .messages
    @State private var showingSchedule = false
    @State private var scheduleDate = Date().addingTimeInterval(3600)
    @State private var editingScheduled: ScheduledMessage?

    enum Pane: Hashable { case messages, people }

    private var memberCount: Int {
        controller.snapshot?.members.filter { $0.channelIDs.contains(channel.id) }.count ?? 0
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $pane) {
                Text("Messages").tag(Pane.messages)
                Text("People (\(memberCount))").tag(Pane.people)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 280)
            .padding(.vertical, 8)
            Divider()
            if pane == .people {
                ChannelMembersView(channel: channel)
            } else {
                messagesPane
            }
        }
        .navigationTitle(channel.name)
        .navigationSubtitle("\(memberCount) member(s)" + (channel.announcementsOnly ? " · announcements only" : "")
                            + (channel.isOpen ? " · open to anyone" : ""))
        .toolbar {
            Button { showingInvite = true } label: { Label("Invite People", systemImage: "qrcode") }
            Button { showingEditor = true } label: { Label("Edit Channel", systemImage: "pencil") }
            Button { confirmingClear = true } label: { Label("Clear Messages", systemImage: "eraser") }
                .help("Delete every message in this channel")
            Button(role: .destructive) { confirmingDelete = true } label: { Label("Delete Channel", systemImage: "trash") }
        }
        .confirmationDialog("Clear all messages in \(channel.name)?", isPresented: $confirmingClear) {
            Button("Clear Messages", role: .destructive) {
                Task { await controller.clearChannel(channel.id); await load() }
            }
        } message: {
            Text("Every message in this channel is deleted, here and on everyone's phones. People stay in the channel, and scheduled messages are kept. This can't be undone.")
        }
        .sheet(item: $editingScheduled) { s in
            ScheduledEditor(message: s).environmentObject(controller)
        }
        .sheet(isPresented: $showingInvite) {
            InviteSheet(channelID: channel.id).environmentObject(controller)
        }
        .sheet(isPresented: $showingEditor) {
            ChannelEditor(existing: channel) { _ in }.environmentObject(controller)
        }
        .confirmationDialog("Delete \(channel.name)?", isPresented: $confirmingDelete) {
            Button("Delete Channel and Messages", role: .destructive) {
                Task { await controller.deleteChannel(id: channel.id) }
            }
        } message: {
            Text("Everyone is removed from the channel and its messages are deleted. This can't be undone.")
        }
        .task {
            // Reload when anything in the store changes (new messages from phones).
            await load()
        }
        .onReceive(controller.$snapshot) { _ in
            Task { await load() }
        }
    }

    private var scheduled: [ScheduledMessage] {
        (controller.snapshot?.scheduled ?? []).filter { $0.channelID == channel.id }
    }

    private var messagesPane: some View {
        VStack(spacing: 0) {
            if !scheduled.isEmpty {
                DisclosureGroup("Scheduled (\(scheduled.count))") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(scheduled) { s in
                            HStack(alignment: .top) {
                                Image(systemName: "clock").foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.sendAt.formatted(date: .abbreviated, time: .shortened)).font(.caption.bold())
                                    Text(s.text).lineLimit(2)
                                }
                                Spacer()
                                Button("Edit") { editingScheduled = s }
                                Button("Send Now") {
                                    Task {
                                        do { try await controller.sendScheduledNow(s.id); await load() }
                                        catch { self.error = error.localizedDescription }
                                    }
                                }
                                Button("Cancel", role: .destructive) { Task { await controller.cancelScheduled(s.id) } }
                            }
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.yellow.opacity(0.12))
                Divider()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if messages.isEmpty {
                            Text("No messages yet.").foregroundStyle(.secondary).padding(.top, 40)
                                .frame(maxWidth: .infinity)
                        }
                        ForEach(messages) { m in
                            MessageRow(message: m)
                                .id(m.id)
                                .contextMenu {
                                    Button("Delete Message", role: .destructive) {
                                        Task { await controller.deleteMessage(m); await load() }
                                    }
                                }
                        }
                    }
                    .padding(16)
                }
                .onChange(of: messages.last?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
            Divider()
            if let error {
                Text(error).foregroundStyle(.red).font(.caption).padding(.top, 6)
            }
            HStack(alignment: .bottom) {
                TextField("Message to \(channel.name) as \(controller.snapshot?.settings.adminDisplayName ?? "Admin")",
                          text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(send)
                Button("Send", action: send)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending)
                Button {
                    scheduleDate = max(scheduleDate, Date().addingTimeInterval(300))
                    showingSchedule = true
                } label: { Image(systemName: "clock") }
                .help("Send later")
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .popover(isPresented: $showingSchedule, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Send later").font(.headline)
                        DatePicker("Date", selection: $scheduleDate, in: Date()..., displayedComponents: .date)
                            .datePickerStyle(.stepperField)
                        DatePicker("Time", selection: $scheduleDate, in: Date()..., displayedComponents: .hourAndMinute)
                            .datePickerStyle(.stepperField)
                        Text("If the server isn't running at that time, the message goes out as soon as it starts again.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Spacer()
                            Button("Cancel") { showingSchedule = false }
                            Button("Schedule", action: scheduleDraft).keyboardShortcut(.defaultAction)
                        }
                    }
                    .padding(16)
                    .frame(width: 340)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
        }
    }

    private func scheduleDraft() {
        let text = draft
        let date = scheduleDate
        error = nil
        Task {
            do {
                try await controller.schedule(text, in: channel.id, at: date)
                draft = ""
                showingSchedule = false
            } catch {
                self.error = error.localizedDescription
                showingSchedule = false
            }
        }
    }

    private func load() async {
        messages = await controller.messages(in: channel.id)
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        sending = true
        error = nil
        Task {
            do {
                try await controller.post(text, in: channel.id)
                draft = ""
                await load()
            } catch {
                self.error = error.localizedDescription
            }
            sending = false
        }
    }
}

/// Who is in one channel, and who may post in it.
struct ChannelMembersView: View {
    @EnvironmentObject var controller: ServerController
    let channel: Channel
    @State private var selection = Set<Member.ID>()
    @State private var sortOrder = [KeyPathComparator(\Member.name, comparator: .localizedStandard)]
    @State private var pendingRemoval = Set<Member.ID>()

    private var members: [Member] {
        (controller.snapshot?.members ?? []).filter { $0.channelIDs.contains(channel.id) }.sorted(using: sortOrder)
    }

    private func removalTitle(_ ids: Set<Member.ID>) -> String {
        if ids.count == 1, let m = members.first(where: { ids.contains($0.id) }) { return "Remove \(m.name) from \(channel.name)?" }
        return "Remove \(ids.count) people from \(channel.name)?"
    }

    private func role(_ m: Member) -> String {
        if m.isAdmin { return "Global admin" }
        if m.adminChannelIDs.contains(channel.id) { return "Channel admin" }
        if channel.announcementsOnly { return m.postChannelIDs.contains(channel.id) ? "Channel poster" : "Reads only" }
        return "Member"
    }

    var body: some View {
        VStack(spacing: 0) {
            if members.isEmpty {
                Text("Nobody has joined yet. Click Invite People to get a QR code.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(members, selection: $selection, sortOrder: $sortOrder) {
                    TableColumn("App Open") { m in
                        AppOpenStatus(isOpen: controller.openMemberIDs.contains(m.id))
                    }
                    .width(64)
                    TableColumn("Name", value: \.name)
                    TableColumn("Role") { m in
                        Text(role(m)).foregroundStyle(m.canPost(in: channel) ? Color.primary : Color.secondary)
                    }
                    .width(150)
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
                        Button("Remove \(ids.count) People from \(channel.name)…", role: .destructive) { pendingRemoval = ids }
                    } else if let id = ids.first, let m = members.first(where: { $0.id == id }) {
                        if channel.announcementsOnly && !m.isAdmin(of: channel.id) {
                            let can = m.postChannelIDs.contains(channel.id)
                            Button(can ? "Remove Channel Poster" : "Make Channel Poster") {
                                Task { await controller.setCanPost(m.id, in: channel.id, !can) }
                            }
                        }
                        if !m.isAdmin {
                            let chAdmin = m.adminChannelIDs.contains(channel.id)
                            Button(chAdmin ? "Remove Channel Admin" : "Make Channel Admin") {
                                Task { await controller.setChannelAdmin(m.id, of: channel.id, !chAdmin) }
                            }
                        }
                        Button(m.isAdmin ? "Remove Global Admin" : "Make Global Admin (all channels)") {
                            Task { await controller.setAdmin(m.id, !m.isAdmin) }
                        }
                        Divider()
                        Button("Remove from \(channel.name)…", role: .destructive) { pendingRemoval = [m.id] }
                    }
                }
                .onDeleteCommand { if !selection.isEmpty { pendingRemoval = selection } }
            }
            HStack(alignment: .top) {
                Text(channel.announcementsOnly
                     ? "Right-click a person to make them a channel poster (post here), a channel admin (post and clear messages here), or a global admin (every channel). Shift- or Command-click to select several."
                     : "Everyone in this channel can post. Right-click a person to make them a channel admin, who can also clear messages. Shift- or Command-click to select several.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !selection.isEmpty { Text("\(selection.count) selected").foregroundStyle(.secondary) }
                Button("Remove…", role: .destructive) { pendingRemoval = selection }
                    .disabled(selection.isEmpty)
            }
            .padding(10)
        }
        .confirmationDialog(removalTitle(pendingRemoval),
                            isPresented: Binding(get: { !pendingRemoval.isEmpty }, set: { if !$0 { pendingRemoval = [] } })) {
            Button("Remove", role: .destructive) {
                let ids = pendingRemoval
                Task { await controller.removeMembers(ids, from: channel.id) }
                selection.subtract(ids)
                pendingRemoval = []
            }
        } message: {
            Text("They stop getting this channel's messages. They can join again with the invite link or password.")
        }
    }
}

/// Change the text or time of a scheduled message.
struct ScheduledEditor: View {
    @EnvironmentObject var controller: ServerController
    @Environment(\.dismiss) private var dismiss
    let message: ScheduledMessage
    @State private var text = ""
    @State private var date = Date()
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Scheduled Message").font(.title2.bold())
            TextField("Message", text: $text, axis: .vertical)
                .lineLimit(3...8)
                .textFieldStyle(.roundedBorder)
            DatePicker("Date", selection: $date, in: Date()..., displayedComponents: .date)
                .datePickerStyle(.stepperField)
            DatePicker("Time", selection: $date, in: Date()..., displayedComponents: .hourAndMinute)
                .datePickerStyle(.stepperField)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    Task {
                        do { try await controller.updateScheduled(message.id, text: text, at: date); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 440)
        .onAppear { text = message.text; date = message.sendAt }
    }
}

/// QR code and link that add someone to a channel without typing its password.
struct InviteSheet: View {
    @EnvironmentObject var controller: ServerController
    @Environment(\.dismiss) private var dismiss
    let channelID: String
    @State private var confirmingReset = false
    @State private var copied = false

    private var channel: Channel? { controller.snapshot?.channels.first { $0.id == channelID } }

    var body: some View {
        VStack(spacing: 14) {
            Text("Invite people to \(channel?.name ?? "")").font(.title2.bold())
            if let channel, let link = controller.inviteURL(for: channel) {
                if let qr = QRCode.image(for: link) {
                    Image(nsImage: qr).interpolation(.none).resizable().frame(width: 240, height: 240)
                }
                Text("People scan this with their phone camera while on the church Wi-Fi, then type their name. No password needed. You can also print it or send the link.")
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                Text(link).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                HStack {
                    Button(copied ? "Copied" : "Copy Link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(link, forType: .string)
                        copied = true
                    }
                    Button("Make New Link…") { confirmingReset = true }
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 460)
        .confirmationDialog("Make a new invite link?", isPresented: $confirmingReset) {
            Button("Make New Link", role: .destructive) {
                Task { await controller.resetInvite(for: channelID); copied = false }
            }
        } message: {
            Text("The old QR code and link stop working. People who already joined stay in the channel.")
        }
    }
}

struct MessageRow: View {
    let message: Message
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(message.authorName).font(.subheadline.bold())
                if message.fromAdmin {
                    Text("Office").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.yellow.opacity(0.3), in: Capsule())
                }
                Text(message.sentAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(message.text).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Create or edit a channel.
struct ChannelEditor: View {
    @EnvironmentObject var controller: ServerController
    @Environment(\.dismiss) private var dismiss
    let existing: Channel?
    let onDone: (String?) -> Void

    @State private var name = ""
    @State private var password = ""
    @State private var announcementsOnly = true   // new channels start as announcements only
    /// Editing a channel that has a password: true once "Remove Password" is clicked.
    @State private var removePassword = false
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? "New Channel" : "Edit \(existing!.name)").font(.title2.bold())
            Form {
                TextField("Name", text: $name, prompt: Text("For example, Volunteers"))
                if hasSavedPassword && !removePassword {
                    HStack {
                        SecureField("New password", text: $password, prompt: Text("Leave blank to keep the current one"))
                        Button("Remove Password") { removePassword = true; password = "" }
                    }
                } else {
                    SecureField("Password", text: $password, prompt: Text("Leave blank for an open channel"))
                }
                Toggle("Announcements only (only this Mac and admins can post)", isOn: $announcementsOnly)
            }
            if willBeOpen {
                Text(announcementsOnly
                     ? "Open channel: anyone on the church Wi-Fi can see it in the app and join. Only you and admins can post."
                     : "Open channel: anyone on the church Wi-Fi can see it in the app, join, and post with any name they like. For event updates, consider turning on Announcements only.")
                    .font(.footnote).foregroundStyle(announcementsOnly ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("People join with the password or the channel's invite QR code. Each channel needs a different password. Changing a password doesn't remove people who already joined.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(existing == nil ? "Create" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 460)
        .onAppear {
            if let e = existing { name = e.name; announcementsOnly = e.announcementsOnly }
        }
    }

    private var hasSavedPassword: Bool { existing.map { !$0.isOpen } ?? false }

    /// No password means an open channel. An existing password is kept unless removed.
    private var willBeOpen: Bool {
        password.isEmpty && (!hasSavedPassword || removePassword)
    }

    private func save() {
        saving = true
        error = nil
        Task {
            do {
                if let e = existing {
                    try await controller.updateChannel(id: e.id, name: name,
                                                       password: password.isEmpty ? nil : password,
                                                       announcementsOnly: announcementsOnly, open: willBeOpen)
                    onDone(e.id)
                } else {
                    try await controller.createChannel(name: name, password: password, announcementsOnly: announcementsOnly)
                    await controller.refresh()
                    let id = controller.snapshot?.channels.first { $0.name.caseInsensitiveCompare(name.trimmingCharacters(in: .whitespaces)) == .orderedSame }?.id
                    onDone(id)
                }
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            saving = false
        }
    }
}
#endif
