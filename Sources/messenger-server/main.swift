import Foundation
import MessengerCore
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
setvbuf(stdout, nil, _IOLBF, 0)

// Headless server. Usage:
//   messenger-server [--data DIR] [--web DIR] [--https-port N] [--setup-port N]
//                    [--org NAME] [--contact EMAIL] [--channel "Name=password"] [--announce-channel "Name=password"]   ("Name=" makes an open channel)
var args = Array(CommandLine.arguments.dropFirst())
func take(_ flag: String) -> [String] {
    var out: [String] = []
    while let i = args.firstIndex(of: flag), i + 1 < args.count {
        out.append(args[i + 1]); args.removeSubrange(i...(i + 1))
    }
    return out
}
let home = FileManager.default.homeDirectoryForCurrentUser
let dataDir = URL(fileURLWithPath: take("--data").last ?? home.appendingPathComponent(".onsite").path)
let webDir = URL(fileURLWithPath: take("--web").last ?? FileManager.default.currentDirectoryPath + "/Web")

if let h = take("--test-push-host").last { MessengerServer.allowTestPushHost(h) }
let server = try MessengerServer(dataDirectory: dataDir, webRoot: webDir)
var settings = await server.store.settings
if let p = take("--https-port").last.flatMap(Int.init) { settings.httpsPort = p }
if let p = take("--setup-port").last.flatMap(Int.init) { settings.setupPort = p }
if let o = take("--org").last { settings.organizationName = o }
if let c = take("--contact").last { settings.contactEmail = c }
await server.store.updateSettings(settings)

for (flag, announce) in [("--channel", false), ("--announce-channel", true)] {
    for spec in take(flag) {
        let parts = spec.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)  // "Name=" makes an open channel
        guard parts.count == 2 else { continue }
        let existing = await server.store.channels.contains { $0.name == parts[0] }
        if !existing {
            do { try await server.store.createChannel(name: parts[0], password: parts[1], announcementsOnly: announce) }
            catch { print("Could not create channel \(parts[0]): \(error.localizedDescription)") }
        }
    }
}

let addrs = server.addresses(settings: settings)
print("Data folder: \(dataDir.path)")
print("Phone setup page: \(addrs.setupURL)")
print("Phone app:        \(addrs.appURL)")
try await server.run(shutdownOnSignals: true, onReady: { print("Server is running.") })
await server.store.saveNow()
