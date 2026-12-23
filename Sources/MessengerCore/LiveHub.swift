import Foundation

/// Fans out live updates to phones that have the app open (Server-Sent Events).
/// Phones that are closed get a push notification instead.
actor LiveHub {
    private struct Listener {
        let memberID: String
        let continuation: AsyncStream<String>.Continuation
    }
    private var listeners: [UUID: Listener] = [:]
    private var pingTask: Task<Void, Never>?
    private var onConnectionsChanged: (@Sendable () -> Void)?

    func setOnConnectionsChanged(_ handler: @escaping @Sendable () -> Void) { onConnectionsChanged = handler }

    /// People who have the app open right now.
    var openMemberIDs: Set<String> { Set(listeners.values.map(\.memberID)) }

    func subscribe(memberID: String) -> (UUID, AsyncStream<String>) {
        let id = UUID()
        var cont: AsyncStream<String>.Continuation!
        let stream = AsyncStream<String>(bufferingPolicy: .bufferingNewest(100)) { cont = $0 }
        listeners[id] = Listener(memberID: memberID, continuation: cont)
        startPinging()
        onConnectionsChanged?()
        return (id, stream)
    }

    func remove(_ id: UUID) {
        listeners.removeValue(forKey: id)?.continuation.finish()
        onConnectionsChanged?()
    }

    var connectionCount: Int { listeners.count }

    func send(event: String, json: String, toMembers memberIDs: Set<String>) {
        let frame = "event: \(event)\ndata: \(json)\n\n"
        for l in listeners.values where memberIDs.contains(l.memberID) {
            l.continuation.yield(frame)
        }
    }

    func closeAll() {
        for l in listeners.values { l.continuation.finish() }
        listeners.removeAll()
        pingTask?.cancel()
        pingTask = nil
    }

    private func startPinging() {
        guard pingTask == nil else { return }
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                await self?.ping()
            }
        }
    }

    private func ping() {
        for l in listeners.values { l.continuation.yield(": ping\n\n") }
    }
}
