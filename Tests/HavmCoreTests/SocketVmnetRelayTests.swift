import Foundation
import Logging
import Testing
@testable import HavmCore

/// Log lines a test can wait for; filled from the relay's pump threads.
final class CapturedLogs: @unchecked Sendable {
    struct Line { var level: Logger.Level; var message: String }
    private let lock = NSLock()
    private var lines: [Line] = []

    func append(_ line: Line) { lock.lock(); lines.append(line); lock.unlock() }

    /// True once `condition` holds for the lines so far, false after two seconds.
    func wait(_ condition: ([Line]) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            lock.lock(); let snapshot = lines; lock.unlock()
            if condition(snapshot) { return true }
            usleep(10_000)
        }
        return false
    }
}

struct CapturingLogHandler: LogHandler {
    let sink: CapturedLogs
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .trace
    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }
    func log(event: LogEvent) {
        sink.append(.init(level: event.level, message: event.message.description))
    }
}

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

    // MARK: - Host keepalive

    // A locally administered MAC and RFC 5737 documentation addresses.
    private let guestMAC: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x00, 0x01]
    private let guestIP: [UInt8] = [192, 0, 2, 10]
    private let hostIP: [UInt8] = [192, 0, 2, 1]

    /// The ARP announcement a Linux guest sends once DHCP gives it an address.
    private func guestAnnouncement() -> [UInt8] {
        ARPFrame.request(from: .init(mac: guestMAC, ip: guestIP), for: guestIP)
    }

    private func readFrame(_ fd: Int32) -> [UInt8]? {
        guard let prefix = readExactly(fd, 4) else { return nil }
        let length = prefix.reduce(0) { $0 << 8 | Int($1) }
        return readExactly(fd, length)
    }

    @Test("Once the guest has shown its address, the relay keeps asking the host for its own on the guest's behalf")
    func keepaliveAnnouncesGuestToHost() throws {
        let pair = try streamPair()
        defer { close(pair.daemon) }
        let host = hostIP
        let relay = try SocketVmnetRelay(
            streamFD: pair.relay,
            hostKeepalive: .init(interval: 0.1) { host }
        )
        relay.start()
        defer { relay.stop() }
        setReadTimeout(pair.daemon)

        let announcement = guestAnnouncement()
        let guest = relay.guestFileHandle.fileDescriptor
        _ = announcement.withUnsafeBytes { write(guest, $0.baseAddress, announcement.count) }
        #expect(readFrame(pair.daemon) == announcement)

        // The guest is silent from here on; the next two frames can only be
        // the relay's own.
        let expected = ARPFrame.request(from: .init(mac: guestMAC, ip: guestIP), for: hostIP)
        #expect(readFrame(pair.daemon) == expected)
        #expect(readFrame(pair.daemon) == expected)
    }

    @Test("No keepalive before the guest has an address, nor without a host address, nor when not asked for")
    func keepaliveStaysQuietWithoutAddresses() throws {
        func framesWithin(_ keepalive: SocketVmnetRelay.HostKeepalive?, guestSpeaks: Bool) throws -> Int {
            let pair = try streamPair()
            defer { close(pair.daemon) }
            let relay = try SocketVmnetRelay(streamFD: pair.relay, hostKeepalive: keepalive)
            relay.start()
            defer { relay.stop() }
            var count = 0
            if guestSpeaks {
                let announcement = guestAnnouncement()
                let guest = relay.guestFileHandle.fileDescriptor
                _ = announcement.withUnsafeBytes { write(guest, $0.baseAddress, announcement.count) }
                setReadTimeout(pair.daemon)
                #expect(readFrame(pair.daemon) == announcement)
            }
            var tv = timeval(tv_sec: 0, tv_usec: 400_000)
            setsockopt(pair.daemon, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            while readFrame(pair.daemon) != nil { count += 1 }
            return count
        }
        let host = hostIP
        #expect(try framesWithin(.init(interval: 0.1) { host }, guestSpeaks: false) == 0)
        #expect(try framesWithin(.init(interval: 0.1) { nil }, guestSpeaks: true) == 0)
        #expect(try framesWithin(nil, guestSpeaks: true) == 0)
    }

    @Test("The guest's address is read from ARP and IPv4 frames; probes and other traffic name nobody")
    func stationLearning() {
        func station(_ frame: [UInt8]) -> ARPFrame.Station? {
            frame.withUnsafeBytes { ARPFrame.station(sending: $0) }
        }
        let guest = ARPFrame.Station(mac: guestMAC, ip: guestIP)
        #expect(station(guestAnnouncement()) == guest)

        // An ARP probe (address conflict detection) carries sender 0.0.0.0.
        #expect(station(ARPFrame.request(from: .init(mac: guestMAC, ip: [0, 0, 0, 0]), for: guestIP)) == nil)

        // Minimal IPv4 frame: Ethernet header, then source address at offset 26.
        var ipv4 = [UInt8](repeating: 0, count: 60)
        ipv4.replaceSubrange(6..<12, with: guestMAC)
        ipv4[12] = 0x08; ipv4[13] = 0x00
        ipv4.replaceSubrange(26..<30, with: guestIP)
        #expect(station(ipv4) == guest)

        var ipv6 = ipv4
        ipv6[12] = 0x86; ipv6[13] = 0xdd
        #expect(station(ipv6) == nil)
        #expect(station([UInt8](repeating: 0, count: 10)) == nil)
    }

    /// The ARP reply the host sends back when a keepalive reached it.
    private func hostReply(from sender: [UInt8] = [192, 0, 2, 1], to target: [UInt8]? = nil) -> [UInt8] {
        let hostMAC: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x00, 0x02]
        var frame = ARPFrame.request(from: .init(mac: hostMAC, ip: sender), for: target ?? guestIP)
        frame.replaceSubrange(0..<6, with: guestMAC)
        frame[21] = 2                                          // operation: reply
        frame.replaceSubrange(32..<38, with: guestMAC)
        return frame
    }

    @Test("An ARP reply names its sender and target; requests and other frames are not replies")
    func replyParsing() {
        func reply(_ frame: [UInt8]) -> ARPFrame.Reply? {
            frame.withUnsafeBytes { ARPFrame.reply(in: $0) }
        }
        let parsed = reply(hostReply())
        #expect(parsed?.senderIP == hostIP)
        #expect(parsed?.targetIP == guestIP)
        #expect(reply(guestAnnouncement()) == nil)
        #expect(reply([UInt8](repeating: 0, count: 20)) == nil)
    }

    @Test("The watch reports a host that stops answering once, and its return once, with the gap")
    func watchReportsTransitionsOnly() {
        var watch = KeepaliveWatch(missThreshold: 2)
        let t0 = Date(timeIntervalSince1970: 1_000)
        func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

        // A healthy start: the first answer is reported once as the baseline.
        #expect(watch.probeSent(host: hostIP, guest: guestIP, at: at(0)) == nil)
        #expect(watch.replySeen(senderIP: hostIP, targetIP: guestIP, at: at(0.01))?.level == .info)
        #expect(watch.probeSent(host: hostIP, guest: guestIP, at: at(15)) == nil)
        #expect(watch.replySeen(senderIP: hostIP, targetIP: guestIP, at: at(15.01)) == nil)

        // One unanswered probe is tolerated; the second in a row is reported, and only once.
        #expect(watch.probeSent(host: hostIP, guest: guestIP, at: at(30)) == nil)
        #expect(watch.probeSent(host: hostIP, guest: guestIP, at: at(45)) == nil)
        let down = watch.probeSent(host: hostIP, guest: guestIP, at: at(60))
        #expect(down?.level == .warning)
        #expect(down?.message.contains("192.0.2.1") == true)
        #expect(watch.probeSent(host: hostIP, guest: guestIP, at: at(75)) == nil)

        // A reply from someone else, or to someone else, does not count.
        #expect(watch.replySeen(senderIP: [192, 0, 2, 99], targetIP: guestIP, at: at(76)) == nil)
        #expect(watch.replySeen(senderIP: hostIP, targetIP: [192, 0, 2, 99], at: at(76)) == nil)

        let back = watch.replySeen(senderIP: hostIP, targetIP: guestIP, at: at(75.01))
        #expect(back?.level == .notice)
        // Probes at 30, 45 and 60 went unanswered; the gap runs from 30 to the reply.
        #expect(back?.message.contains("3 unanswered") == true)
        #expect(back?.message.contains("45 s") == true)
    }

    @Test("A host that never answers is reported once, not as a stream of warnings")
    func watchHostThatNeverAnswers() {
        var watch = KeepaliveWatch(missThreshold: 2)
        var reports: [KeepaliveWatch.Report] = []
        for i in 0..<10 {
            if let r = watch.probeSent(host: hostIP, guest: guestIP, at: Date(timeIntervalSince1970: Double(i) * 15)) {
                reports.append(r)
            }
        }
        #expect(reports.count == 1)
        #expect(reports.first?.message.contains("never") == true)
    }

    @Test("Why no keepalive goes out is reported when the reason changes, not every interval")
    func watchReportsSkipReasonChanges() {
        var watch = KeepaliveWatch(missThreshold: 2)
        #expect(watch.skipped(.noGuestAddress) == nil)          // normal while the guest boots
        #expect(watch.skipped(.noHostAddress)?.level == .warning)
        #expect(watch.skipped(.noHostAddress) == nil)
        #expect(watch.probeSent(host: hostIP, guest: guestIP, at: Date())?.level == .notice)
        #expect(watch.skipped(.noHostAddress)?.level == .warning)
    }

    @Test("The relay logs a host that stops answering its keepalive, and its return")
    func relayLogsKeepaliveAnswers() throws {
        let pair = try streamPair()
        defer { close(pair.daemon) }
        let host = hostIP
        let sink = CapturedLogs()
        let relay = try SocketVmnetRelay(
            streamFD: pair.relay,
            hostKeepalive: .init(interval: 0.05) { host },
            logger: Logger(label: "test") { _ in CapturingLogHandler(sink: sink) }
        )
        relay.start()
        defer { relay.stop() }
        setReadTimeout(pair.daemon)

        let announcement = guestAnnouncement()
        let guest = relay.guestFileHandle.fileDescriptor
        _ = announcement.withUnsafeBytes { write(guest, $0.baseAddress, announcement.count) }
        #expect(readFrame(pair.daemon) == announcement)
        // Leave three keepalives unanswered.
        for _ in 0..<3 { _ = readFrame(pair.daemon) }
        #expect(sink.wait { $0.contains { $0.level == .warning && $0.message.contains("never answered") } })

        let reply = hostReply()
        let prefixed = header(reply.count) + reply
        _ = prefixed.withUnsafeBytes { write(pair.daemon, $0.baseAddress, prefixed.count) }
        #expect(sink.wait { $0.contains { $0.message.contains("answering") } })
    }

    @Test("The keepalive frame is a well-formed broadcast ARP request")
    func keepaliveFrameLayout() {
        let frame = ARPFrame.request(from: .init(mac: guestMAC, ip: guestIP), for: hostIP)
        #expect(frame.count == 60)
        #expect(Array(frame[0..<6]) == [UInt8](repeating: 0xff, count: 6))
        #expect(Array(frame[6..<12]) == guestMAC)
        #expect(Array(frame[12..<22]) == [0x08, 0x06, 0x00, 0x01, 0x08, 0x00, 6, 4, 0x00, 0x01])
        #expect(Array(frame[22..<28]) == guestMAC)
        #expect(Array(frame[28..<32]) == guestIP)
        #expect(Array(frame[38..<42]) == hostIP)
    }
}
