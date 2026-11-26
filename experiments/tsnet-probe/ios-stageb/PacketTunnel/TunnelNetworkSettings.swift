import Foundation
import NetworkExtension

struct H2TLocalJIT {
    static let interfaceAddress = "10.7.1.1"
    static let peerAddress = "10.7.0.1"
    static let hostMask = "255.255.255.255"

    private static let peerBytes: [UInt8] = [10, 7, 0, 1]
    private let permittedSources: [[UInt8]]

    init(tailnetIPv4: String) {
        let octets = tailnetIPv4.split(separator: ".").compactMap { UInt8($0) }
        permittedSources = octets.count == 4 ? [[10, 7, 1, 1], octets] : [[10, 7, 1, 1]]
    }

    static func isLocalPeer(_ packet: Data, at offset: Int) -> Bool {
        guard packet.count >= 20, packet.first.map({ $0 >> 4 }) == 4 else { return false }
        return packet.dropFirst(offset).prefix(4).elementsEqual(peerBytes)
    }

    func reflectedPacket(_ packet: Data) -> Data? {
        guard Self.isLocalPeer(packet, at: 16) else { return nil }
        let bytes = Array(packet.prefix(20))
        let headerLength = Int(bytes[0] & 0x0f) * 4
        let totalLength = Int(bytes[2]) * 256 + Int(bytes[3])
        guard headerLength >= 20, headerLength <= totalLength, totalLength == packet.count,
              permittedSources.contains(where: { bytes[12..<16].elementsEqual($0) }) else { return nil }
        // Swapping the two 32-bit addresses preserves the IPv4 and TCP/UDP
        // one's-complement sums. Ports, payload, and fragmentation stay intact.
        var reply = packet
        let start = reply.startIndex
        reply.replaceSubrange((start + 12)..<(start + 20), with: bytes[16..<20] + bytes[12..<16])
        return reply
    }
}

// Route and DNS configuration for split-tunnel and IPv4 exit-node modes.
func h2tTunnelSettings(ipv4: String, fullTunnel: Bool, dnsServers: [String], dnsDomains: [String], magicDNS: Bool, localJIT: Bool = false, allowLocalNetwork: Bool = false, useNetworkDNSInSplitTunnel: Bool = false) -> NEPacketTunnelNetworkSettings {
    let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
    settings.mtu = 1280
    if #available(iOS 27, macOS 27, *), fullTunnel && allowLocalNetwork {
        // Ask iOS to classify local traffic using the current physical path.
        // Keep the explicit JIT route and the exit node's IPv4 default route.
        settings.includeAllNetworks = .iPv4
        settings.excludeLocalNetworks = .iPv4
    }
    let addresses = localJIT ? [ipv4, H2TLocalJIT.interfaceAddress] : [ipv4]
    let ipv4Settings = NEIPv4Settings(addresses: addresses,
                                     subnetMasks: addresses.map { _ in H2TLocalJIT.hostMask })
    var routes = fullTunnel ? [NEIPv4Route.default()] : [
        NEIPv4Route(destinationAddress: "100.64.0.0", subnetMask: "255.192.0.0")
    ]
    if localJIT {
        routes.append(NEIPv4Route(destinationAddress: H2TLocalJIT.peerAddress,
                                  subnetMask: H2TLocalJIT.hostMask))
    }
    ipv4Settings.includedRoutes = routes
    settings.ipv4Settings = ipv4Settings

    // A default IPv4 route captures normal DNS traffic as well as application
    // traffic. Without explicit resolver settings iOS may continue consulting
    // a DNS configuration that is no longer reachable through the tunnel.
    // Full tunnel resolves all names through the VPN. Split tunnel only
    // overrides advertised tailnet suffixes, retaining normal system DNS.
    if fullTunnel {
        // The engine's DNS service resolves private peer names and forwards
        // public queries using Headscale's advertised resolver configuration.
        let servers = magicDNS ? ["100.100.100.100"] : (dnsServers.isEmpty ? ["1.1.1.1", "1.0.0.1"] : dnsServers)
        let dns = NEDNSSettings(servers: servers)
        dns.matchDomains = [""]
        dns.searchDomains = dnsDomains
        settings.dnsSettings = dns
    } else if !useNetworkDNSInSplitTunnel && !dnsDomains.isEmpty && (magicDNS || !dnsServers.isEmpty) {
        let dns = NEDNSSettings(servers: magicDNS ? ["100.100.100.100"] : dnsServers)
        dns.matchDomains = dnsDomains
        dns.searchDomains = dnsDomains
        settings.dnsSettings = dns
        // MagicDNS service IP is within 100.64.0.0/10.
    } else {
        settings.dnsSettings = nil
    }
    return settings
}
