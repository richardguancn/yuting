import Darwin
import Foundation
import Network

struct NetworkInterfaceAddress: Identifiable, Equatable, Sendable {
    var id: String { "\(interface):\(ip)" }
    let interface: String
    let ip: String
}

final class NetworkAddressResolver {
    private static let virtualPrefixes: [String] = [
        "lo", "utun", "tun", "tap", "ppp", "awdl", "llw",
        "gif", "stf", "anpi", "ap", "bridge", "vmnet", "vboxnet",
        "docker", "veth", "tailscale", "wg", "feth", "ipsec",
    ]

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.gdy.yuting.server.network-monitor")

    func startMonitoring(onChange: @escaping @Sendable ([NetworkInterfaceAddress]) -> Void) {
        onChange(Self.listPhysicalLANAddresses())
        monitor.pathUpdateHandler = { _ in
            onChange(Self.listPhysicalLANAddresses())
        }
        monitor.start(queue: queue)
    }

    func stopMonitoring() {
        monitor.cancel()
    }

    static func listPhysicalLANAddresses() -> [NetworkInterfaceAddress] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(firstAddr) }

        var candidates: [NetworkInterfaceAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let ifa = ptr.pointee

            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let flags = Int32(ifa.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let isPointToPoint = (flags & IFF_POINTOPOINT) != 0
            guard isUp && isRunning && !isLoopback && !isPointToPoint else {
                continue
            }

            let name = String(cString: ifa.ifa_name)
            if virtualPrefixes.contains(where: { name.hasPrefix($0) }) {
                continue
            }

            var sin = sockaddr_in()
            memcpy(&sin, addr, MemoryLayout<sockaddr_in>.size)
            let hostOrder = UInt32(bigEndian: sin.sin_addr.s_addr)
            guard isUsableLANIPv4(hostOrder) else {
                continue
            }

            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var rawAddr = sin.sin_addr
            guard inet_ntop(AF_INET, &rawAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }
            let ipString = String(cString: buf)
            candidates.append(NetworkInterfaceAddress(interface: name, ip: ipString))
        }

        candidates.sort { lhs, rhs in
            sortKey(lhs) < sortKey(rhs)
        }

        var seenIPs = Set<String>()
        var deduped: [NetworkInterfaceAddress] = []
        for item in candidates {
            if seenIPs.insert(item.ip).inserted {
                deduped.append(item)
            }
        }
        return deduped
    }

    private static func isUsableLANIPv4(_ ip: UInt32) -> Bool {
        let b0 = (ip >> 24) & 0xFF
        let b1 = (ip >> 16) & 0xFF
        // 0.0.0.0/8 (unspecified)
        if b0 == 0 { return false }
        // 127.0.0.0/8 (loopback)
        if b0 == 127 { return false }
        // 169.254.0.0/16 (link-local)
        if b0 == 169 && b1 == 254 { return false }
        // 224.0.0.0/4 (multicast & reserved >= 224)
        if b0 >= 224 { return false }
        // 198.18.0.0/15 (benchmark / proxy fake-ip)
        if b0 == 198 && (b1 == 18 || b1 == 19) { return false }
        // 100.64.0.0/10 (CGNAT / Tailscale / virtual VPN)
        if b0 == 100 && (b1 >= 64 && b1 <= 127) { return false }
        return true
    }

    private static func sortKey(_ item: NetworkInterfaceAddress) -> (Int, Int, String, String) {
        if item.interface == "en0" {
            return (0, 0, item.interface, item.ip)
        }
        if item.interface.hasPrefix("en"),
           let num = Int(item.interface.dropFirst(2)) {
            return (1, num, item.interface, item.ip)
        }
        return (2, 0, item.interface, item.ip)
    }
}
