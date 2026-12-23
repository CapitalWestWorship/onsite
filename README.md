# OnSite

OnSite is a private messaging server for a church that runs on a Mac (macOS 14 Sonoma or later) on your local network. Volunteers and staff join channels from their phones with a channel password. They can then chat and get push notifications, even when the app is closed.

OnSite is a companion to OnDeck. It has the same features as OnSite, with its own name, icon, bundle ID (`local.onsite.server`) and data folder (`~/Library/Application Support/OnSite`).

* **Mac app** (Swift and SwiftUI) runs the server and is where you manage channels, people and messages.
* **Phone app** is a Progressive Web App (PWA) that people add to their Home Screen. It works on iPhone (iOS 16.4 or later) and on Android (Chrome).
* **Local network only.** Phones can only connect while they're on your Wi‑Fi. The Mac never accepts connections from the internet.
* **No Apple Developer account needed.**

## How it works

| Piece | What it does |
|---|---|
| HTTPS server, port 8443 | Serves the phone app and its API. It uses a certificate from the app's own local certificate authority (CA). |
| Setup page, plain HTTP on port 8080 | Serves only the setup instructions and the CA certificate, so phones can trust the HTTPS server. |
| Channels | People join a channel with its password or its invite QR code. Every channel needs a different password. A channel can instead be *open*: it has no password and is listed in the phone app for anyone on the Wi-Fi to join. A channel can also be *announcements only*, where only the Mac and people allowed to post can post. |
| Clearing a channel | On the Mac, click **Clear Messages** in a channel's toolbar. Global admins and that channel's admins can also do it from the phone app's ⋯ menu. People who are only allowed to post can't. Messages disappear from open phones right away. |
| Message history | Messages are deleted after 30 days by default. Change it, or set it to Never, in **Settings › Message history**. |
| Scheduled messages | In a channel, type a message and click the clock next to **Send** to pick a date and time. Pending messages show at the top of the channel, where you can edit, send now, or cancel them. If the server isn't running at that time, the message goes out as soon as it starts again. |
| Roles | In a channel's **People** tab, right-click a person. **Make Channel Poster** lets them post in that announcements-only channel. **Make Channel Admin** lets them post and clear messages in that channel only. **Make Global Admin** gives them both in every channel they've joined. Phones with the app open update right away. |
| Push notifications | Standard Web Push. Every notification is encrypted for each phone (RFC 8291) and sent through Apple's or Google's push service. Those services deliver it but can't read it. This is the only outbound internet traffic. |
| Live updates | While the app is open, new messages arrive straight from the Mac over the local network. |
| Storage | A single JSON file plus the certificate files, in `~/Library/Application Support/OnSite/`. |
| Trusted certificate (optional, recommended) | Let's Encrypt certificate for a name like `bell.yourdomain.org`, verified through a temporary DNS record at Cloudflare (ACME dns-01). The code is in `PublicCertificate.swift`. |

## Build the Mac app

You need the Xcode Command Line Tools (or Xcode 16 or later). To install the Command Line Tools:

```bash
xcode-select --install
```

Then, in this folder:

```bash
./build-app.sh
```

This creates `build/OnSite.app`, ad-hoc signed, plus an installer, `build/OnSite 0.1.0.dmg`, to share with another server Mac (open it and drag the app into Applications). Both use only tools built into macOS (`hdiutil`, `codesign`). The first build downloads the Swift packages listed below and takes a few minutes. You can move the app to `/Applications`.

**Opening it on another Mac:** an app built on one Mac and copied to another is quarantined. Open it once. When macOS blocks it, go to **System Settings › Privacy & Security** and click **Open Anyway**. An app you build on the same Mac usually opens normally.

The first time the server starts, macOS may ask whether OnSite can accept incoming network connections or access the local network. Choose **Allow**.

## First-time setup on the Mac

1. Open **Settings** in the app. Enter the church name and the name to show on office messages. Then enter a **contact email**. Apple and Google require one for push notifications, and they only use it if something goes wrong.
2. Create channels in the sidebar under **Channels › New Channel…**. For example, "Volunteers" and "Staff (announcements only)". Each channel needs its own password. Leave the password blank for an open channel anyone can join. To open an existing channel, click **Remove Password** in Edit Channel. Short passwords are allowed, but they're easier to guess, so use something longer for staff channels. Wrong guesses are limited to 8 per phone every 10 minutes.
3. On your router, set up a **DHCP reservation** so the Mac always gets the same IP address. Phones connect to that address.
4. Keep the Mac awake and the app running. The app stops the Mac from going to sleep while the server is running, and it keeps running in the menu bar after you close the window.

## Recommended: trusted certificate, so phones need no setup

With an address on your church's domain, OnSite gets a free certificate from Let's Encrypt that phones already trust, and renews it automatically. Volunteers then never install anything.

The easiest way is the guided setup: click **Set Up Phone Access…** on the Server screen or in Settings. It walks through the steps below with links, checks the token before saving it, and shows the certificate's progress. The same steps, written out:

1. **Move the domain's DNS to Cloudflare (free).** The domain stays registered where it is (for example Namecheap).
   1. At dash.cloudflare.com, click **Add a domain**, enter the domain, and choose the **Free** plan. Check that it copied your existing records, such as your website and email.
   2. At your registrar (for example Namecheap › Domain List › Manage › Nameservers › **Custom DNS**), enter the two Cloudflare nameservers. Cloudflare emails you when the domain is active.
2. **Create a key for the Mac.** In Cloudflare, go to **My Profile › API Tokens › Create Token** and use the **Edit zone DNS** template. Under Zone Resources, choose **Specific zone** and pick your domain. Click **Create Token** and copy it.
3. **In OnSite › Settings › Phone access:**
   1. Enter a new address for this Mac, such as `bell.yourdomain.org`, and paste the token.
   2. Click **Save**. The app adds a DNS record pointing that name at the Mac's local network address, gets the certificate (this takes about a minute), and switches to port 443, so the address has no port number.
   3. The status line shows when it's done.

Notes:
* The name only works on your Wi‑Fi, because it points to a private address. Nothing on the Mac is reachable from the internet.
* The app keeps the DNS record up to date if the Mac's address changes. It only ever edits records it created, and won't take over an existing name such as `www`.
* Some routers block public names that point to private addresses ("DNS rebinding protection"). If phones can't open the address on your Wi‑Fi, allow the name in the router's settings, or add a local DNS entry for it.
* The token is stored in a file only your Mac account can read, and it is only ever sent to Cloudflare.

## Inviting people (the easy way)

Open a channel and click the **QR code** button (Invite People). People scan it with their phone camera while on the church Wi‑Fi:

* **iPhone:** Safari opens and asks them to tap **Share › Add to Home Screen**. They open **OnSite** from the Home Screen, type their name, tap **Join**, and allow notifications.
* **Android:** Chrome opens. They type their name, tap **Join**, and allow notifications. Chrome then offers to install the app.

No password is typed. You can print the QR code or send the link. **Make New Link** turns off the old one. Channel passwords still work too, for example to add a second channel from the ⋯ menu.

## Setting up a phone without a domain (local certificate)

On the **Server** screen, there's a QR code for the setup page. Each person:

1. Joins the church Wi‑Fi and scans the QR code.
2. Downloads and installs the certificate:
   * **iPhone:** go to Settings › Profile Downloaded › Install. Then go to **Settings › General › About › Certificate Trust Settings** and turn on full trust for *"… Messaging CA"*.
   * **Android:** go to Settings › Security › Encryption & credentials › Install a certificate › CA certificate.
3. Opens the app link. On iPhone, tap **Share › Add to Home Screen** and open the app from the Home Screen. Push notifications only work that way on iPhone.
4. Enters their name and the channel password, then taps **Turn on** for notifications.

People can join more channels later from the ⋯ menu.

## Managing people

* **People** in the sidebar lists everyone with their channels and how many of their devices have notifications on. Right-click a person to send a test notification, remove them from a channel, or remove them completely, which signs them out on every device.
* Changing a channel's password stops new people from joining with the old password. People who already joined stay in the channel until you remove them.

## Security notes

* **Passwords:** channel passwords are stored only as PBKDF2-SHA256 hashes. After 8 wrong passwords from one device, it has to wait 10 minutes.
* **Login tokens:** each phone gets a random token. The server stores only a SHA-256 hash of it.
* **Channel access:** every request checks channel membership on the server. A member of one channel can't read or post in another.
* **Certificate authority:** the local CA is *name-constrained* to `.local`, `localhost` and private LAN addresses (10/8, 172.16/12, 192.168/16, 127/8). Even if its key were stolen, it couldn't be used to impersonate real websites on people's phones. The key never leaves the Mac.
* **Push endpoints:** the server only accepts push endpoints at Apple, Google (FCM), Mozilla and Microsoft push services, and it doesn't follow redirects. A member can't make the Mac send requests to other machines on your network.
* **Office name:** members can't use the office's display name.
* **Phone app:** it uses a strict Content Security Policy and never inserts message text as HTML.
* **Invite links:** each channel's invite code is random (96 bits) and covered by the same wrong-guess limit as passwords. Resetting it turns off the old link.
* **Let's Encrypt:** the ACME client and Cloudflare code are in `PublicCertificate.swift`. Private keys and the token are written owner-only (0600). The certificate is only used if it matches its key and hasn't expired. Otherwise the app falls back to the local certificate.
* **Setup page:** it is plain HTTP, because phones don't trust the certificate yet. The CA's SHA-256 fingerprint appears on the setup page and in the Mac app. Careful users can compare the two.
* **Data folder:** it contains the CA private key and all messages. Back it up and keep it private.

## Dependencies

Only these packages are used directly. Each comes from Apple, the Swift Server Workgroup, or the Hummingbird project, which is a Swift Server Workgroup incubated web framework.

| Package | Who | Why |
|---|---|---|
| [hummingbird](https://github.com/hummingbird-project/hummingbird) (Hummingbird, HummingbirdTLS) | Hummingbird project | HTTP/HTTPS server and routing |
| [swift-nio](https://github.com/apple/swift-nio), [swift-nio-ssl](https://github.com/apple/swift-nio-ssl) | Apple | Networking and TLS underneath Hummingbird |
| [swift-crypto](https://github.com/apple/swift-crypto) | Apple | P-256 keys, AES-GCM, HKDF, HMAC, SHA-256 |
| [swift-certificates](https://github.com/apple/swift-certificates) | Apple | Creating the local CA and server certificate |
| [swift-service-lifecycle](https://github.com/swift-server/swift-service-lifecycle) | Swift Server Workgroup | Starting and stopping the two servers together |

Their own transitive dependencies are all Apple packages (swift-log, swift-collections, swift-asn1 and others), pinned in `Package.resolved`. `async-http-client` also appears in `Package.resolved` because Hummingbird's own test tools reference it. It is not compiled into this app.

The Web Push code (`Sources/MessengerCore/Push.swift`) is written from the standards and checked against the official RFC 8291 test vector. It is not a third-party library.

## Project layout

```
Package.swift                 Swift package definition
build-app.sh                  Builds "OnSite.app" and the .dmg installer
Packaging/                    Info.plist and app icon
Sources/MessengerCore/        Server: store, API routes, certificates, push, live updates
Sources/OnSite/ macOS SwiftUI app (admin)
Sources/messenger-server/     Headless server for testing (flags listed at the top of main.swift)
Tests/MessengerCoreTests/     Unit tests (swift test). ACMETests runs the full certificate flow against Let's Encrypt's Pebble test server when ACME_TEST_DIR is set.
Web/app/                      Phone app (PWA): HTML, CSS, JS, service worker, icons
Web/setup.html                Phone setup page
```

## Troubleshooting

* **"A port is already in use":** another copy is running, or another program is using port 8443 or 8080. Quit the other copy, or change the ports in Settings.
* **Phone says the connection isn't private:** the certificate isn't installed, or on iPhone full trust isn't turned on (step 2 above). The phone may also be using an address that isn't in the certificate. Use the address shown in the app.
* **No notifications on iPhone:** check the app was opened from the Home Screen and not from Safari, that iOS is 16.4 or later, and that notifications are allowed under Settings › Notifications › OnSite. Use ⋯ › *Send me a test notification* to check.
* **The Mac's IP address changed:** the server certificate is re-issued automatically on the next start. Phones need the new address, so set up a DHCP reservation.
