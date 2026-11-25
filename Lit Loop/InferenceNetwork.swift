import Darwin
import Foundation

enum InferenceNetworkMode: String, CaseIterable {
    case local, tailscale, lan
}

enum InferenceNetwork {
    struct Interface {
        let name: String
        let ip: String
    }

    static var interfaces: [Interface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return [] }
        defer { freeifaddrs(list) }
        var result: [Interface] = []
        var next: UnsafeMutablePointer<ifaddrs>? = list
        while let node = next {
            let entry = node.pointee
            next = entry.ifa_next
            guard let addr = entry.ifa_addr, addr.pointee.sa_family == AF_INET,
                  entry.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = host.withUnsafeBytes { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
                result.append(.init(name: String(cString: entry.ifa_name), ip: ip))
            }
        }
        return result
    }

    static var lanAddress: String? {
        interfaces.first { $0.name.hasPrefix("en") || $0.name.hasPrefix("bridge") }?.ip
    }

    static func tailscaleAddress() async -> String? {
        await Task.detached(priority: .utility) {
            let paths = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                         "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
            guard let binary = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
            let command = Process(), stdout = Pipe()
            command.executableURL = URL(fileURLWithPath: binary)
            command.arguments = ["ip", "-4"]
            command.standardOutput = stdout
            command.standardError = FileHandle.nullDevice
            do {
                try command.run()
                let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(2))
                while command.isRunning && clock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
                guard !command.isRunning else { command.terminate(); return nil }
                guard command.terminationStatus == 0,
                      let data = try stdout.fileHandleForReading.readToEnd(),
                      let ip = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      interfaces.contains(where: { $0.ip == ip && $0.name.hasPrefix("utun") }) else { return nil }
                return ip
            } catch { if command.isRunning { command.terminate() }; return nil }
        }.value
    }
}
