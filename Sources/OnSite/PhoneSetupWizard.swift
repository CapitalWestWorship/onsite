#if os(macOS)
import SwiftUI
import MessengerCore

/// Step-by-step setup for phone access with a trusted certificate:
/// domain on Cloudflare, an address for this Mac, an API token, then the certificate.
struct PhoneSetupWizard: View {
    @EnvironmentObject var controller: ServerController
    @Environment(\.dismiss) private var dismiss

    enum Step: Int, CaseIterable {
        case intro, cloudflare, address, token, certificate
        var title: String {
            switch self {
            case .intro: return "Set Up Phone Access"
            case .cloudflare: return "1. Put your domain on Cloudflare"
            case .address: return "2. Choose an address for this Mac"
            case .token: return "3. Create a Cloudflare API token"
            case .certificate: return "4. Get the certificate"
            }
        }
    }

    @State private var step: Step = .intro
    @State private var rootDomain = ""
    @State private var hostLabel = "messenger"
    @State private var token = ""
    @State private var checking = false
    @State private var checkResult: (ok: Bool, message: String)?
    @State private var started = false

    private var fullAddress: String {
        let root = rootDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let label = hostLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return label.isEmpty || root.isEmpty ? "" : "\(label).\(root)"
    }
    private var addressValid: Bool { MessengerServer.isValidDomain(fullAddress) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(step.title).font(.title2.bold()).padding([.horizontal, .top], 20).padding(.bottom, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            Divider()
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                if step != .intro {
                    Button("Back") { go(-1) }.disabled(controller.certificateBusy)
                }
                nextButton
            }
            .padding(16)
        }
        .frame(width: 600, height: 520)
        .onAppear(perform: prefill)
        .onChange(of: fullAddress) { checkResult = nil }
    }

    // MARK: - Steps

    @ViewBuilder private var content: some View {
        switch step {
        case .intro:
            Text("This lets phones open OnSite without installing a security certificate. It takes about 15 minutes, and you only do it once. The certificate renews itself after that.")
            Text("You need:").bold()
            bullet("A domain name your church owns, such as yourchurch.org, and the login for the company it was bought from (for example Namecheap or GoDaddy).")
            bullet("A free Cloudflare account. Cloudflare will run the domain's DNS. Your website and email keep working.")
            Text("Phones only reach this Mac on the church Wi-Fi. Nothing on this Mac is opened to the internet.")
                .foregroundStyle(.secondary)

        case .cloudflare:
            Text("If your domain already shows **Active** in Cloudflare, skip to the next step.")
            numbered(1, "Sign in or create a free account at Cloudflare, then choose **Add a domain** and enter your domain. Pick the **Free** plan.")
            link("Open Cloudflare", "https://dash.cloudflare.com/")
            numbered(2, "Cloudflare copies your current DNS records. Check that your website and email records (A, CNAME, MX, TXT) are in the list before you continue.")
            numbered(3, "Cloudflare shows two nameservers. At the company you bought the domain from, replace the nameservers with those two. If DNSSEC is turned on there, turn it off first.")
            link("How to change nameservers at Namecheap", "https://www.namecheap.com/support/knowledgebase/article.aspx/767/10/how-to-change-dns-for-a-domain/")
            link("Cloudflare's guide to adding a domain", "https://developers.cloudflare.com/dns/zone-setups/full-setup/setup/")
            numbered(4, "Wait until Cloudflare emails you that the domain is active. This is often under an hour, but can take a day. You can quit this window and come back.")

        case .address:
            Text("Phones will open the app at this address. Use a name that isn't already part of your website.")
            LabeledContent("Your domain") {
                TextField("Domain", text: $rootDomain, prompt: Text("yourchurch.org"))
                    .textFieldStyle(.roundedBorder)
            }
            LabeledContent("Name for this Mac") {
                TextField("Name", text: $hostLabel, prompt: Text("messenger"))
                    .textFieldStyle(.roundedBorder)
            }
            if !fullAddress.isEmpty {
                HStack(spacing: 6) {
                    Text("Address:")
                    Text(fullAddress).bold().textSelection(.enabled)
                }
                if !addressValid {
                    Text("Type only the domain (like yourchurch.org) and a single word for the name.")
                        .foregroundStyle(.red)
                }
            }

        case .token:
            Text("The token lets this Mac change DNS records for your domain only, so it can prove to Let's Encrypt that you own it.")
            numbered(1, "Open API Tokens in Cloudflare and click **Create Token**.")
            link("Open Cloudflare API Tokens", "https://dash.cloudflare.com/profile/api-tokens")
            numbered(2, "Next to **Edit zone DNS**, click **Use template**.")
            numbered(3, "Under **Zone Resources**, choose **Include › Specific zone › \(rootDomain.isEmpty ? "your domain" : rootDomain.lowercased())**.")
            numbered(4, "Click **Continue to summary**, then **Create Token**, and copy the token. Cloudflare shows it only once.")
            SecureField("Cloudflare API token", text: $token,
                        prompt: Text(controller.hasCloudflareToken ? "A token is saved. Paste a new one to replace it." : "Paste the token here"))
                .textFieldStyle(.roundedBorder)
                .onChange(of: token) { checkResult = nil }
            HStack {
                Button("Check Token") { check() }
                    .disabled(checking || (token.isEmpty && !controller.hasCloudflareToken))
                if checking { ProgressView().controlSize(.small) }
            }
            if let r = checkResult {
                Label(r.message, systemImage: r.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(r.ok ? Color.green : Color.red)
                    .textSelection(.enabled)
            }

        case .certificate:
            Text("This Mac will point **\(fullAddress)** at its address on your network, then get a free certificate from Let's Encrypt. It usually takes a minute or two.")
            if started || controller.certificateBusy || controller.certificateReady {
                HStack(alignment: .top, spacing: 8) {
                    if controller.certificateBusy { ProgressView().controlSize(.small) }
                    else if controller.certificateReady { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                    else { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                    Text(controller.certificateStatus ?? "Starting…").textSelection(.enabled)
                }
            }
            if controller.certificateReady && !controller.certificateBusy {
                Text("All set. Open a channel and click **Invite People** to get a QR code for phones. On iPhone, people tap Share › Add to Home Screen.")
            }
        }
    }

    @ViewBuilder private var nextButton: some View {
        switch step {
        case .intro, .cloudflare:
            Button("Continue") { go(1) }.keyboardShortcut(.defaultAction)
        case .address:
            Button("Continue") { go(1) }.keyboardShortcut(.defaultAction).disabled(!addressValid)
        case .token:
            Button("Continue") { go(1) }.keyboardShortcut(.defaultAction).disabled(checkResult?.ok != true)
        case .certificate:
            if controller.certificateReady && !controller.certificateBusy
                && (started || controller.snapshot?.settings.publicDomain == fullAddress) {
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            } else {
                Button(started ? "Try Again" : "Get Certificate") { getCertificate() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(controller.certificateBusy)
            }
        }
    }

    // MARK: - Actions

    private func go(_ delta: Int) {
        if let next = Step(rawValue: step.rawValue + delta) { step = next }
    }

    private func prefill() {
        guard let saved = controller.snapshot?.settings.publicDomain else { return }
        let parts = saved.split(separator: ".", maxSplits: 1).map(String.init)
        if parts.count == 2 { hostLabel = parts[0]; rootDomain = parts[1] }
    }

    private func check() {
        checking = true
        checkResult = nil
        Task {
            checkResult = await controller.checkCloudflare(token: token, domain: fullAddress)
            checking = false
        }
    }

    private func getCertificate() {
        started = true
        let newToken = token
        Task {
            await controller.setUpPhoneAccess(domain: fullAddress, token: newToken)
            token = ""
        }
    }

    // MARK: - Layout helpers

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("•")
            Text(LocalizedStringKey(text)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func numbered(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(n).").bold().frame(width: 18, alignment: .trailing)
            Text(LocalizedStringKey(text)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func link(_ title: String, _ url: String) -> some View {
        Link(destination: URL(string: url)!) {
            Label(title, systemImage: "arrow.up.right.square")
        }
        .padding(.leading, 26)
    }
}
#endif
