import Foundation
import LoomSharedModels
import NIOCore
import NIOPosix

/// Keeps another device's traffic off Loom's own ports on this Mac.
///
/// The MCP endpoint trusts its callers because it binds loopback. Loom re-originates
/// everything it proxies, so with LAN device connection on, a phone that asked the proxy
/// for `127.0.0.1:9092` arrived there from loopback — inside the boundary, with every
/// write tool. The proxy's own listeners count too: reached over loopback, they would
/// launder the device into "this Mac" for a second hop.
///
/// Judged on the address a connection actually **landed on**, never on the host the
/// client named: `localhost`, `0.0.0.0`, `::1` and any public name resolving to
/// `127.0.0.1` are the same destination. Nothing is written before the check. Every
/// other local port stays reachable, because pointing a phone at a dev server on this
/// Mac is ordinary use.
///
/// ponytail: one hop deep. A different proxy running on this Mac relays from loopback
/// like any local process, and Loom cannot see past it.
enum ControlPortGuard {
    /// This process's bound proxy listeners — apart from `ReservedPorts.shared`, whose
    /// entries also decide which ports an endpoint or a listener move may take.
    static let listeners = ReservedPorts()

    /// The refusal for a connection made for `client`, or nil when it may proceed. An
    /// unknown client is not assumed to be this Mac.
    static func refusal(client: String?, upstream: Channel) -> ControlPortError? {
        if let client, SourceDevice.kind(forIP: client) == .local { return nil }
        guard let remote = upstream.remoteAddress, let port = remote.port, let ip = remote.ipAddress,
              // This Mac's own LAN address is this Mac too: both ends are then the same.
              SourceDevice.kind(forIP: ip) == .local || ip == upstream.localAddress?.ipAddress,
              let holder = ReservedPorts.shared.holder(of: port) ?? listeners.holder(of: port)
        else { return nil }
        return ControlPortError(client: client ?? "unknown", port: port, holder: holder)
    }
}

struct ControlPortError: Error, LocalizedError {
    let client: String
    let port: Int
    let holder: String

    var errorDescription: String? {
        """
        Refused: \(client) is not this Mac, and port \(port) here is \(holder), which only this \
        Mac may reach. Loom forwarded nothing.
        """
    }
}

extension ClientBootstrap {
    /// `connect`, failing when `client` may not reach where it landed. Every connection
    /// opened on a client channel's behalf goes through here; exchanges are checked in
    /// `NIOStreamingForwarder.runExchange`, which also reuses connections.
    ///
    /// `refusingOn` records the refusal for callers with no flow to carry the error.
    func connect(
        host: String, port: Int, for client: Channel, refusingOn listener: ConnectionRefusal.Listener? = nil
    ) -> EventLoopFuture<Channel> {
        let peer = client.remoteAddress?.ipAddress
        return connect(host: host, port: port).flatMap { upstream in
            guard let refusal = ControlPortGuard.refusal(client: peer, upstream: upstream) else {
                return upstream.eventLoop.makeSucceededFuture(upstream)
            }
            upstream.close(promise: nil)
            Log.proxy.error("\(refusal.localizedDescription, privacy: .public)")
            if let listener {
                RefusalLog.shared.record(ConnectionRefusal(
                    listener: listener, peer: peer, reason: refusal.localizedDescription
                ))
            }
            return upstream.eventLoop.makeFailedFuture(refusal)
        }
    }
}
