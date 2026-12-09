import Foundation
import Testing
@testable import HavmCore

/// The relay sits between two socket types that cannot talk to each other
/// directly: Virtualization.framework wants a datagram socket carrying one
/// Ethernet frame per datagram, and the socket_vmnet daemon speaks a stream
/// where each frame is prefixed with its length as a 4-byte big-endian integer.
///
/// These tests stand in for both ends with plain socketpairs: `daemon` plays
/// socket_vmnet, and the relay's `guestFileHandle` plays the VM.
@Suite struct SocketVmnetRelayTests {

    /// A connected stream pair: `relay` is handed to the relay, `daemon` is
    /// what the test reads and writes as if it were socket_vmnet.
    private func streamPair() throws -> (relay: Int32, daemon: Int32) {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw SocketVmnetError.socketpair(errno)
        }
        return (fds[0], fds[1])
    }

    /// Fail a blocked read after two seconds instead of hanging the suite.
    private func setReadTimeout(_ fd: Int32) {
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress! + done, count - done) }
            if n <= 0 { return nil }
            done += n
        }
        return buffer
    }

    private func readDatagram(_ fd: Int32) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: 65536)
        let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, 65536) }
        return n > 0 ? Array(buffer[0..<n]) : nil
    }

    private func frame(_ length: Int, seed: UInt8) -> [UInt8] {
        (0..<length).map { UInt8(truncatingIfNeeded: $0) &+ seed }
    }

    private func header(_ length: Int) -> [UInt8] {
        withUnsafeBytes(of: UInt32(length).bigEndian) { Array($0) }
    }

    @Test("A frame from the guest reaches the daemon with a big-endian length prefix")
    func guestToDaemon() throws {
        let pair = try streamPair()
        defer { close(pair.daemon) }
        let relay = try SocketVmnetRelay(streamFD: pair.relay)
        relay.start()
        defer { relay.stop() }
        setReadTimeout(pair.daemon)

        // 1514 bytes is a full-size Ethernet frame — well past the 2048-byte
        // default send buffer of an AF_UNIX datagram socket once two are
        // queued, which is why the relay has to raise it.
        let payload = frame(1514, seed: 7)
        let guest = relay.guestFileHandle.fileDescriptor
        let sent = payload.withUnsafeBytes { write(guest, $0.baseAddress, payload.count) }
        #expect(sent == payload.count)

        #expect(readExactly(pair.daemon, 4) == header(1514))
        #expect(readExactly(pair.daemon, 1514) == payload)
    }

    @Test("Frames from the daemon reach the guest one datagram each, however the stream is chunked")
    func daemonToGuest() throws {
        let pair = try streamPair()
        defer { close(pair.daemon) }
        let relay = try SocketVmnetRelay(streamFD: pair.relay)
        relay.start()
        defer { relay.stop() }
        let guest = relay.guestFileHandle.fileDescriptor
        setReadTimeout(guest)

        let first = frame(60, seed: 1)
        let second = frame(1514, seed: 2)
        // Two frames in one stream, cut at a point that splits the second
        // frame's length prefix: a stream has no message boundaries, so the
        // relay must reassemble by the prefix, not by what one read returns.
        let stream = header(60) + first + header(1514) + second
        let cut = 4 + 60 + 2
        for chunk in [Array(stream[0..<cut]), Array(stream[cut...])] {
            let n = chunk.withUnsafeBytes { write(pair.daemon, $0.baseAddress, chunk.count) }
            #expect(n == chunk.count)
            usleep(20_000)
        }

        #expect(readDatagram(guest) == first)
        #expect(readDatagram(guest) == second)
    }

    @Test("A length prefix larger than any Ethernet frame stops the relay instead of desynchronising")
    func oversizedFrameStopsRelay() throws {
        let pair = try streamPair()
        defer { close(pair.daemon) }
        let relay = try SocketVmnetRelay(streamFD: pair.relay)
        relay.start()
        defer { relay.stop() }
        setReadTimeout(pair.daemon)

        let bogus = header(SocketVmnetRelay.maxFrameSize + 1)
        _ = bogus.withUnsafeBytes { write(pair.daemon, $0.baseAddress, bogus.count) }

        // The relay gives up on the daemon connection, which the daemon side
        // sees as end-of-stream.
        var byte: UInt8 = 0
        #expect(read(pair.daemon, &byte, 1) == 0)
    }

    @Test("stop() returns promptly while both directions are idle")
    func stopWhileIdle() throws {
        let pair = try streamPair()
        defer { close(pair.daemon) }
        let relay = try SocketVmnetRelay(streamFD: pair.relay)
        relay.start()
        let started = Date()
        relay.stop()
        relay.stop()  // idempotent
        #expect(Date().timeIntervalSince(started) < 1.0)
    }

    @Test("Connecting to a socket nobody listens on names the path and the fix")
    func connectFailureIsExplained() {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("havm-absent-\(UUID().uuidString).sock").path
        do {
            _ = try SocketVmnetRelay.connect(path: path)
            Issue.record("connect unexpectedly succeeded")
        } catch {
            let text = "\(error)"
            #expect(text.contains(path))
            #expect(text.contains("socket_vmnet"))
        }
    }

    @Test("connect() reaches a listening Unix socket")
    func connectToListener() throws {
        // /tmp rather than the long per-user temporary directory: the path
        // has to fit in sockaddr_un.sun_path (104 bytes).
        let path = "/tmp/havm-svr-\(UUID().uuidString.prefix(8)).sock"
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(listener); unlink(path) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8))
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bound == 0)
        #expect(listen(listener, 1) == 0)

        let relay = try SocketVmnetRelay.connect(path: path)
        relay.stop()
    }

    @Test("network.socket_vmnet_path is decoded and trimmed; blank means unset")
    func configKey() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("havm-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("config.yml")

        try """
        network:
          type: bridge
          socket_vmnet_path: " /opt/homebrew/var/run/socket_vmnet.bridged.en1 "
        """.write(toFile: path.path, atomically: true, encoding: .utf8)
        let config = try loadConfig(path: path.path)
        #expect(config.effectiveSocketVmnetPath == "/opt/homebrew/var/run/socket_vmnet.bridged.en1")
        #expect(config.effectiveNetworkType == .bridge)

        try "network:\n  socket_vmnet_path: \"  \"\n".write(toFile: path.path, atomically: true, encoding: .utf8)
        #expect(try loadConfig(path: path.path).effectiveSocketVmnetPath == nil)
        #expect(HavmConfig().effectiveSocketVmnetPath == nil)
    }
}
