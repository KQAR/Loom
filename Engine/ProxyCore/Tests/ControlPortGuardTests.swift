import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import LoomProxyCore
import LoomSharedModels

/// Another device must not reach Loom's own ports *through* Loom, on any path, and this
/// Mac must not notice the rule exists.
///
/// The client is a real `curl` talking to the proxy on this Mac's LAN address, which is
/// what makes its source address a non-loopback one; aimed at `127.0.0.1` the same
/// command is this Mac. Both directions run through one table, so a refusal can never be
/// a case that was broken anyway.
@Suite("Loom's own ports are for this Mac only", .timeLimit(.minutes(1)))
struct ControlPortGuardTests {
    enum Path: String, CaseIterable {
        case http, bufferedByRule, connect, connectSniffed, connectSilentClient, socks, webSocket
    }

    @Test(.enabled(if: LANAddress.primaryIPv4() != nil, "needs a LAN IPv4 address"), arguments: Path.allCases)
    func aLANClientIsRefused_andThisMacIsNot(path: Path) async throws {
        let lan = try #require(LANAddress.primaryIPv4())
        let target = try await listen(greets: path == .connectSilentClient)
        let port = try #require(target.localAddress?.port)
        ReservedPorts.shared.reserve(port, holder: "a test's control port")
        defer { ReservedPorts.shared.release(port) }

        let engine = ProxyEngine(
            forwarder: NIOStreamingForwarder(group: MultiThreadedEventLoopGroup.singleton),
            caStore: InMemoryCAStore()
        )
        let proxy = try await engine.start(port: 0, host: "0.0.0.0", socksPort: 0)
        let socks = try #require(await engine.status().socksPort)
        if path == .bufferedByRule {
            try await engine.addRule(TrafficRule(
                name: "buffer", match: RuleMatch(urlPattern: "*"),
                actions: RuleActions(rewriteResponse: ResponseRewriteAction(setHeaders: [HeaderPair(name: "X-A", value: "1")]))
            ))
        }
        if path == .connectSniffed || path == .connectSilentClient {
            await engine.setSSLScope(SSLScope(enabled: true, include: ["*"]))
        }

        // This Mac first: for the exchange paths that leaves a pooled connection behind,
        // which the device's request must not inherit.
        let local = await fetch(path, via: "127.0.0.1", proxy: proxy, socks: socks, target: port)
        #expect(local.contains("SECRET"), "\(path) from this Mac: \(local)")
        let remote = await fetch(path, via: lan, proxy: proxy, socks: socks, target: port)
        #expect(!remote.contains("SECRET"), "\(path) from \(lan): \(remote)")

        // Another local port stays reachable: a phone on a dev server here is ordinary use.
        ReservedPorts.shared.release(port)
        let allowed = await fetch(path, via: lan, proxy: proxy, socks: socks, target: port)
        #expect(allowed.contains("SECRET"), "\(path) to an unreserved port: \(allowed)")

        await engine.stopForTest()
        try? await target.close().get()
    }

    /// The second hop: through the proxy back into the proxy, which would make the
    /// device's next request arrive from loopback.
    @Test(.enabled(if: LANAddress.primaryIPv4() != nil, "needs a LAN IPv4 address"))
    func aLANClientCannotUseTheProxyToReachTheProxy() async throws {
        let lan = try #require(LANAddress.primaryIPv4())
        let engine = ProxyEngine(
            forwarder: NIOStreamingForwarder(group: MultiThreadedEventLoopGroup.singleton),
            caStore: InMemoryCAStore()
        )
        let proxy = try await engine.start(port: 0, host: "0.0.0.0", socksPort: 0)
        let socks = try #require(await engine.status().socksPort)
        for (host, port) in [("127.0.0.1", proxy), ("localhost", socks), (lan, proxy)] {
            let before = RefusalLog.shared.snapshot().total
            let answer = await curl(["-p", "-x", "http://\(lan):\(proxy)", "http://\(host):\(port)/"])
            #expect(!answer.contains("origin-form"), "reached Loom's own listener at \(host):\(port): \(answer)")
            #expect(RefusalLog.shared.snapshot().total > before, "a refusal must be readable by the agent")
        }
        await engine.stopForTest()
        #expect(ControlPortGuard.listeners.holder(of: proxy) == nil, "a stopped listener gives its port back")
    }

    // MARK: -

    private func fetch(_ path: Path, via host: String, proxy: Int, socks: Int, target: Int) async -> String {
        // A name, not an address, so the check has to work on where it resolved to.
        let url = "http://localhost:\(target)/"
        let http = ["-x", "http://\(host):\(proxy)"]
        return switch path {
        case .http, .bufferedByRule: await curl(http + [url])
        case .connect, .connectSniffed: await curl(http + ["-p", url])
        // Says nothing, so only the speculative upstream connection can hear the greeting.
        case .connectSilentClient:
            await run("/usr/bin/nc", ["-w", "2", host, "\(proxy)"], input: "CONNECT localhost:\(target) HTTP/1.1\r\n\r\n")
        case .socks: await curl(["--socks5-hostname", "\(host):\(socks)", url])
        case .webSocket:
            await curl(http + [
                "-H", "Connection: Upgrade", "-H", "Upgrade: websocket",
                "-H", "Sec-WebSocket-Version: 13", "-H", "Sec-WebSocket-Key: AAAAAAAAAAAAAAAAAAAAAA==", url,
            ])
        }
    }

    private func curl(_ arguments: [String]) async -> String {
        // `-q` first, or the user's own ~/.curlrc applies.
        await run("/usr/bin/curl", ["-q", "-s", "--noproxy", "", "--max-time", "3"] + arguments)
    }

    private func run(_ tool: String, _ arguments: [String], input: String = "") async -> String {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            let output = Pipe(), stdin = Pipe()
            process.standardOutput = output
            // Left open after the input: an EOF would half-close the connection.
            process.standardInput = stdin
            stdin.fileHandleForWriting.write(Data(input.utf8))
            process.terminationHandler = { _ in
                try? stdin.fileHandleForWriting.close()
                // Read after exit: the answers here are far below a pipe's buffer.
                let data = output.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: String(decoding: data, as: UTF8.self))
            }
            do { try process.run() } catch { continuation.resume(returning: "\(tool) did not run: \(error)") }
        }
    }

    private func listen(greets: Bool) async throws -> Channel {
        try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(SecretServer(greets: greets))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
    }
}

private final class SecretServer: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private let greets: Bool
    init(greets: Bool) { self.greets = greets }

    func channelActive(context: ChannelHandlerContext) {
        if greets { send("SECRET\r\n", context: context) }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !greets else { return }
        let request = String(buffer: unwrapInboundIn(data)).lowercased()
        send(
            request.contains("upgrade: websocket")
                ? "HTTP/1.1 101 SECRET\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nX-A: SECRET\r\n\r\nSECRET"
                : "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nSECRET",
            context: context
        )
    }

    private func send(_ text: String, context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: text)), promise: nil)
    }
}
