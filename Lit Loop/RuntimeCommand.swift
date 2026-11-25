import Darwin
import Foundation

enum RuntimeCommand {
    static func capture(_ executable: URL, _ arguments: [String], timeout: TimeInterval = 10) throws -> String {
        let output = FileManager.default.temporaryDirectory.appending(path: "lit-loop-\(UUID().uuidString).log")
        let log = try LoopPaths.openLog(output)
        defer {
            try? log.close()
            try? FileManager.default.removeItem(at: output)
        }
        let status = try run(executable, arguments, log: log, timeout: timeout)
        guard status == 0 else {
            throw LoopError("\(executable.lastPathComponent) exited with status \(status). Check the executable and its libraries.")
        }
        return try String(contentsOf: output, encoding: .utf8)
    }

    static func run(_ executable: URL, _ arguments: [String], log: FileHandle,
                    timeout: TimeInterval, environment: [String: String]? = nil) throws -> Int32 {
        let child = Process()
        child.executableURL = executable
        child.arguments = arguments
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = log
        child.standardError = log
        try child.run()
        let deadline = DispatchWorkItem {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
        child.waitUntilExit()
        deadline.cancel()
        return child.terminationStatus
    }
}

enum LoopbackPort {
    static func check(_ port: Int) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw LoopError("Could not check the local server port.") }
        defer { close(descriptor) }
        var reuse: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            if errno == EADDRINUSE {
                throw LoopError("Port \(port) is in use. Choose another port in Settings.")
            }
            throw LoopError("Could not bind localhost on port \(port). Check the app’s network access.")
        }
    }
}
