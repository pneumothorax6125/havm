import Foundation
import Logging

/// Errors from connecting to, or relaying for, a socket_vmnet daemon.
public enum SocketVmnetError: Error, CustomStringConvertible {
    case socket(Int32)
    case socketpair(Int32)
    case pipe(Int32)
    case pathTooLong(String)
    case connect(String, Int32)

    public var description: String {
        switch self {
        case .socket(let code):
            return "socket() failed: \(String(cString: strerror(code)))"
        case .socketpair(let code):
            return "socketpair() failed: \(String(cString: strerror(code)))"
        case .pipe(let code):
            return "pipe() failed: \(String(cString: strerror(code)))"
        case .pathTooLong(let path):
            return "network.socket_vmnet_path '\(path)' is too long for a Unix socket address (max 103 bytes)."
        case .connect(let path, let code):
            return "Cannot connect to the socket_vmnet daemon at \(path): \(String(cString: strerror(code))). " +
                "Is socket_vmnet running (as root) and listening on that path? " +
                "See https://github.com/lima-vm/socket_vmnet"
        }
    }
}

/// The ARP a ``SocketVmnetRelay`` reads and writes for its host keepalive.
///
/// Why it exists: when vmnet bridges onto Wi-Fi, the host's own ARP requests
/// for the guest go unanswered. The host can reach the guest only while it
/// still holds an ARP entry learned from traffic the guest sent *to the host*;
/// once that entry ages out (a few idle minutes) the guest is "Host is down"
/// from the Mac it runs on, while the rest of the LAN still reaches it. An ARP
/// request from the guest for the host's address is exactly the traffic that
/// refreshes the entry, so the relay sends one on the guest's behalf.
enum ARPFrame {
    /// A link-layer and IPv4 address pair seen on the wire.
    struct Station: Equatable {
        var mac: [UInt8]
        var ip: [UInt8]
    }

    /// The station that sent `frame`, when the frame says so: the sender of an
    /// Ethernet/IPv4 ARP packet, or the source of an IPv4 packet. Nil for
    /// anything else and for the unspecified address (an ARP probe, a DHCP
    /// discover), which names nobody yet.
    static func station(sending frame: UnsafeRawBufferPointer) -> Station? {
        guard frame.count >= 34 else { return nil }
        let mac: [UInt8]
        let ip: [UInt8]
        switch (frame[12], frame[13]) {
        case (0x08, 0x06):
            // hardware Ethernet (1), protocol IPv4 (0x0800), sizes 6 and 4
            guard frame.count >= 42,
                  frame[14] == 0, frame[15] == 1, frame[16] == 0x08, frame[17] == 0,
                  frame[18] == 6, frame[19] == 4 else { return nil }
            mac = Array(frame[22..<28])
            ip = Array(frame[28..<32])
        case (0x08, 0x00):
            mac = Array(frame[6..<12])
            ip = Array(frame[26..<30])
        default:
            return nil
        }
        guard ip != [0, 0, 0, 0] else { return nil }
        return Station(mac: mac, ip: ip)
    }

    /// A broadcast ARP request from `sender` asking who has `target`, padded
    /// to the 60-byte Ethernet minimum.
    static func request(from sender: Station, for target: [UInt8]) -> [UInt8] {
        var frame: [UInt8] = []
        frame.reserveCapacity(60)
        frame += [0xff, 0xff, 0xff, 0xff, 0xff, 0xff]   // destination: broadcast
        frame += sender.mac                             // source
        frame += [0x08, 0x06]                           // EtherType: ARP
        frame += [0x00, 0x01, 0x08, 0x00, 6, 4]         // Ethernet, IPv4, sizes
        frame += [0x00, 0x01]                           // operation: request
        frame += sender.mac + sender.ip
        frame += [0, 0, 0, 0, 0, 0] + target
        frame += [UInt8](repeating: 0, count: 60 - frame.count)
        return frame
    }
}

/// Addresses of the host's own network interfaces.
public enum HostInterface {
    /// The first IPv4 address assigned to `name` (e.g. `en0`), as four bytes.
    public static func ipv4Address(of name: String) -> [UInt8]? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard String(cString: entry.pointee.ifa_name) == name,
                  let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin_addr.s_addr) { Array($0) }
            }
            return bytes
        }
        return nil
    }
}

/// Bridges a VM's network device to a [socket_vmnet](https://github.com/lima-vm/socket_vmnet)
/// daemon, so a build without the `com.apple.vm.networking` entitlement can
/// still put the guest on the LAN.
///
/// The entitlement gates `VZBridgedNetworkDeviceAttachment` for ordinary
/// processes. A root process may use vmnet's bridged mode without it, which is
/// what socket_vmnet does: it owns the vmnet interface and exchanges Ethernet
/// frames with clients over a Unix socket.
///
/// The two ends do not fit together directly. `VZFileHandleNetworkDeviceAttachment`
/// needs a connected *datagram* socket, one frame per datagram. socket_vmnet
/// speaks a *stream*, each frame prefixed with its length as a 4-byte
/// big-endian integer. This relay owns a datagram socketpair — one end goes to
/// the VM as ``guestFileHandle`` — and pumps frames between the other end and
/// the daemon, adding and stripping the prefix.
public final class SocketVmnetRelay: @unchecked Sendable {
    /// Largest frame accepted in either direction. Far above any Ethernet
    /// frame (1514 bytes at the default MTU); a prefix beyond it means the
    /// stream is out of step, and there is no way to find the next boundary.
    public static let maxFrameSize = 65536

    /// The end of the datagram pair to hand to
    /// `VZFileHandleNetworkDeviceAttachment(fileHandle:)`. Closed when the
    /// handle is deallocated.
    public let guestFileHandle: FileHandle

    /// Keeps the host able to reach the guest when the bridged interface is
    /// Wi-Fi. See ``SocketVmnetRelay/HostKeepalive``.
    public struct HostKeepalive: Sendable {
        /// How often to announce the guest to the host.
        public var interval: TimeInterval
        /// The host's current IPv4 address on the bridged interface, as four
        /// bytes, or nil while it has none. Asked on every announcement, so a
        /// host that changes address is followed.
        public var hostIPv4: @Sendable () -> [UInt8]?

        public init(interval: TimeInterval = 15, hostIPv4: @escaping @Sendable () -> [UInt8]?) {
            self.interval = interval
            self.hostIPv4 = hostIPv4
        }

        /// Announce to whatever address `interface` (e.g. `en0`) holds.
        public static func interface(_ name: String) -> HostKeepalive {
            HostKeepalive { HostInterface.ipv4Address(of: name) }
        }
    }

    private let hostKeepalive: HostKeepalive?
    private let streamFD: Int32
    private let relayFD: Int32
    private let wakeRead: Int32
    private let wakeWrite: Int32
    private let logger: Logger

    private let lock = NSLock()
    private var started = false
    private var stopped = false
    private let pumps = DispatchGroup()

    /// Connect to a socket_vmnet daemon listening at `path`.
    public static func connect(
        path: String,
        hostKeepalive: HostKeepalive? = nil,
        logger: Logger = Logger(label: "havm.socket-vmnet")
    ) throws -> SocketVmnetRelay {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketVmnetError.socket(errno) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            throw SocketVmnetError.pathTooLong(path)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            close(fd)
            throw SocketVmnetError.connect(path, code)
        }
        do {
            return try SocketVmnetRelay(streamFD: fd, hostKeepalive: hostKeepalive, logger: logger)
        } catch {
            close(fd)
            throw error
        }
    }

    /// Wrap an already-connected stream socket to the daemon. The relay takes
    /// ownership of `streamFD` on success and closes it in ``stop()``.
    public init(
        streamFD: Int32,
        hostKeepalive: HostKeepalive? = nil,
        logger: Logger = Logger(label: "havm.socket-vmnet")
    ) throws {
        var pair: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else {
            throw SocketVmnetError.socketpair(errno)
        }
        var wake: [Int32] = [0, 0]
        guard pipe(&wake) == 0 else {
            let code = errno
            close(pair[0]); close(pair[1])
            throw SocketVmnetError.pipe(code)
        }

        // An AF_UNIX datagram socket's send buffer caps the size of a single
        // datagram, and the 2048-byte default is barely one Ethernet frame.
        // Apple's guidance for VZFileHandleNetworkDeviceAttachment is a
        // receive buffer at least twice the send buffer; these are the sizes
        // Lima's vz driver uses.
        for fd in pair {
            var sendSize: Int32 = 1 * 1024 * 1024
            var receiveSize: Int32 = 4 * 1024 * 1024
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sendSize, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveSize, socklen_t(MemoryLayout<Int32>.size))
        }
        // A peer that goes away must surface as an error from write(2), not
        // as a SIGPIPE that takes the whole process (and the VM) down.
        for fd in [streamFD, pair[0], pair[1]] {
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }

        self.hostKeepalive = hostKeepalive
        self.streamFD = streamFD
        self.relayFD = pair[0]
        self.guestFileHandle = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        self.wakeRead = wake[0]
        self.wakeWrite = wake[1]
        self.logger = logger
    }

    deinit {
        stop()
    }

    /// Start pumping frames in both directions. Idempotent.
    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !started, !stopped else { return }
        started = true

        for (name, body) in [("guest-to-daemon", pumpGuestToDaemon), ("daemon-to-guest", pumpDaemonToGuest)] {
            pumps.enter()
            let thread = Thread { [pumps] in
                body()
                pumps.leave()
            }
            thread.name = "havm.socket-vmnet.\(name)"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    /// Stop both pumps, wait for them, and close the daemon connection.
    /// Idempotent; the guest's end stays open until ``guestFileHandle`` goes.
    public func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        let wasStarted = started
        lock.unlock()

        // Closing the write end makes the read end readable (EOF) in both
        // pumps' poll sets — the one signal that reliably wakes a thread
        // blocked on a socket another thread is about to close.
        close(wakeWrite)
        if wasStarted { pumps.wait() }
        close(wakeRead)
        close(streamFD)
        close(relayFD)
    }

    // MARK: - Pumps

    /// Block until `fd` is readable. Returns false when the relay is stopping
    /// or the descriptor has failed.
    private func waitReadable(_ fd: Int32) -> Bool {
        waitReadable(fd, timeoutMilliseconds: -1) == .readable
    }

    private enum Wait { case readable, timedOut, closed }

    /// Block until `fd` is readable, the timeout passes (-1 waits forever),
    /// or the relay is stopping or the descriptor has failed.
    private func waitReadable(_ fd: Int32, timeoutMilliseconds: Int32) -> Wait {
        var fds = [
            pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
            pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
        ]
        while true {
            let n = poll(&fds, 2, timeoutMilliseconds)
            if n < 0 {
                if errno == EINTR { continue }
                return .closed
            }
            if n == 0 { return .timedOut }
            if fds[1].revents != 0 { return .closed }
            if fds[0].revents & Int16(POLLIN) != 0 { return .readable }
            if fds[0].revents != 0 { return .closed }  // POLLHUP / POLLERR / POLLNVAL
        }
    }

    private func readExactly(_ fd: Int32, into buffer: UnsafeMutableRawPointer, count: Int) -> Bool {
        var done = 0
        while done < count {
            guard waitReadable(fd) else { return false }
            let n = read(fd, buffer + done, count - done)
            if n > 0 {
                done += n
            } else if n == 0 {
                return false
            } else if errno != EINTR && errno != EAGAIN {
                return false
            }
        }
        return true
    }

    private func writeAll(_ fd: Int32, _ buffer: UnsafeRawPointer, count: Int) -> Bool {
        var done = 0
        while done < count {
            let n = write(fd, buffer + done, count - done)
            if n > 0 {
                done += n
            } else if errno != EINTR {
                return false
            }
        }
        return true
    }

    private var isStopping: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func pumpGuestToDaemon() {
        // Header and payload share one buffer so a frame leaves in a single
        // write: the daemon then never sees a prefix without its frame.
        let capacity = 4 + Self.maxFrameSize
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 4)
        defer { buffer.deallocate() }

        // The keepalive is sent from this thread, between frames, because it
        // is the only writer to the daemon stream: a second writer could land
        // its bytes inside another frame.
        var guest: ARPFrame.Station?
        var nextAnnouncement = Date().addingTimeInterval(hostKeepalive?.interval ?? 0)

        func send(count: Int) -> Bool {
            buffer.storeBytes(of: UInt32(count).bigEndian, as: UInt32.self)
            guard writeAll(streamFD, buffer, count: 4 + count) else {
                if !isStopping {
                    logger.error("socket_vmnet: daemon connection lost while sending (\(String(cString: strerror(errno)))) — guest network is down until havm restarts")
                }
                return false
            }
            return true
        }

        pump: while true {
            var timeout: Int32 = -1
            if hostKeepalive != nil {
                timeout = Int32(max(0, min(nextAnnouncement.timeIntervalSinceNow, 3600)) * 1000)
            }
            switch waitReadable(relayFD, timeoutMilliseconds: timeout) {
            case .closed:
                break pump
            case .timedOut:
                break
            case .readable:
                let n = read(relayFD, buffer + 4, Self.maxFrameSize)
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    break pump
                }
                if n == 0 { continue }
                if hostKeepalive != nil,
                   let station = ARPFrame.station(sending: UnsafeRawBufferPointer(start: buffer + 4, count: n)) {
                    guest = station
                }
                guard send(count: n) else { break pump }
            }

            guard let keepalive = hostKeepalive, Date() >= nextAnnouncement else { continue }
            nextAnnouncement = Date().addingTimeInterval(keepalive.interval)
            // Nothing to announce until the guest has an address, and nobody
            // to announce it to while the host has none.
            guard let guest, let host = keepalive.hostIPv4(), host != guest.ip else { continue }
            let request = ARPFrame.request(from: guest, for: host)
            request.withUnsafeBytes { (buffer + 4).copyMemory(from: $0.baseAddress!, byteCount: request.count) }
            guard send(count: request.count) else { break pump }
        }
    }

    private func pumpDaemonToGuest() {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.maxFrameSize, alignment: 4)
        defer { buffer.deallocate() }
        var header: UInt32 = 0

        while true {
            guard readExactly(streamFD, into: &header, count: 4) else {
                if !isStopping {
                    logger.error("socket_vmnet: daemon closed the connection — guest network is down until havm restarts")
                }
                break
            }
            let length = Int(UInt32(bigEndian: header))
            guard length <= Self.maxFrameSize else {
                logger.error("socket_vmnet: frame length \(length) exceeds \(Self.maxFrameSize) — stream out of step, closing the daemon connection")
                break
            }
            guard readExactly(streamFD, into: buffer, count: length) else { break }
            if length == 0 { continue }
            deliverToGuest(buffer, count: length)
        }
        // Tell the daemon we are gone, and unblock the other pump's write.
        shutdown(streamFD, SHUT_RDWR)
    }

    /// Hand one frame to the guest. Ethernet is allowed to lose frames, so a
    /// guest that is not draining its queue costs it that frame, not the relay.
    private func deliverToGuest(_ buffer: UnsafeRawPointer, count: Int) {
        for _ in 0..<3 {
            if write(relayFD, buffer, count) >= 0 { return }
            switch errno {
            case EINTR:
                continue
            case ENOBUFS, EAGAIN:
                var out = pollfd(fd: relayFD, events: Int16(POLLOUT), revents: 0)
                _ = poll(&out, 1, 10)
            default:
                return
            }
        }
    }
}
