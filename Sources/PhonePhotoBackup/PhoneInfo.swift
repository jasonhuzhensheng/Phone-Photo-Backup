import Darwin
import Foundation

/// Model and iOS version of a phone connected by USB, asked from the system's own USB service
/// (usbmuxd). Needs no pairing and reads nothing else; nil for Android phones and on any problem.
enum PhoneInfo {
    struct Info: Sendable, Equatable {
        var productType: String
        var systemVersion: String?
    }

    /// `id` is `DeviceBrowser.identifier`, `location` the USB location of the same device.
    static func read(id: String, location: UInt32) async -> Info? {
        await Task.detached(priority: .utility) { try? lookUp(id: id, location: location) }.value
    }

    private struct Failure: Error {}

    private static func lookUp(id: String, location: UInt32) throws -> Info? {
        let list = try Connection()
        defer { list.close() }
        let reply = try list.mux(["MessageType": "ListDevices"])
        let phones = (reply["DeviceList"] as? [[String: Any]] ?? []).filter {
            ($0["Properties"] as? [String: Any])?["ConnectionType"] as? String == "USB"
        }
        // The camera identifier spells the start of the phone's serial in ASCII. Never guess between phones.
        let serialStart = serialPrefix(of: id)
        let match = phones.first { phone in
            let properties = phone["Properties"] as? [String: Any] ?? [:]
            if let serialStart, let serial = properties["SerialNumber"] as? String { return serial.hasPrefix(serialStart) }
            return location != 0 && (properties["LocationID"] as? NSNumber)?.uint32Value == location
        }
        guard let number = match?["DeviceID"] as? Int else { return nil }
        let phone = try Connection()
        defer { phone.close() }
        let connected = try phone.mux(["MessageType": "Connect", "DeviceID": number, "PortNumber": Int(UInt16(62078).bigEndian)])
        guard connected["Number"] as? Int == 0 else { return nil }
        guard let type = try phone.value("ProductType") else { return nil }
        return Info(productType: type, systemVersion: try phone.value("ProductVersion"))
    }

    /// "30303030-3831-…" → "00008130…", when the identifier is made of printable characters.
    static func serialPrefix(of id: String) -> String? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        let bytes = withUnsafeBytes(of: uuid.uuid) { Array($0) }.prefix { $0 != 0 }
        guard bytes.count >= 8, bytes.allSatisfy({ (0x2D...0x7A).contains($0) }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    private final class Connection {
        private let socket: Int32

        init() throws {
            socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard socket >= 0 else { throw Failure() }
            var wait = timeval(tv_sec: 5, tv_usec: 0)
            var on: Int32 = 1
            setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array("/var/run/usbmuxd".utf8)) }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else { Darwin.close(socket); throw Failure() }
        }

        func close() { Darwin.close(socket) }

        /// One request to usbmuxd: 16-byte little-endian header, then a property list.
        func mux(_ message: [String: Any]) throws -> [String: Any] {
            let full = message.merging(["ClientVersionString": "1", "ProgName": "PhonePhotoBackup"]) { a, _ in a }
            let body = try PropertyListSerialization.data(fromPropertyList: full, format: .xml, options: 0)
            var packet = Data()
            for word in [UInt32(16 + body.count), 1, 8, 1] { withUnsafeBytes(of: word.littleEndian) { packet.append(contentsOf: $0) } }
            try send(packet + body)
            let header = try receive(16)
            let size = header.prefix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
            guard size >= 16 else { throw Failure() }
            return try list(receive(Int(size) - 16))
        }

        /// One value from the phone's own service: 4-byte big-endian length, then a property list.
        func value(_ key: String) throws -> String? {
            let body = try PropertyListSerialization.data(
                fromPropertyList: ["Label": "PhonePhotoBackup", "Request": "GetValue", "Key": key], format: .xml, options: 0)
            try send(withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) } + body)
            let size = try receive(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return try list(receive(Int(size)))["Value"] as? String
        }

        private func list(_ data: Data) throws -> [String: Any] {
            guard let dictionary = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { throw Failure() }
            return dictionary
        }

        private func send(_ data: Data) throws {
            var rest = data[...]
            while !rest.isEmpty {
                let sent = rest.withUnsafeBytes { Darwin.send(socket, $0.baseAddress, $0.count, 0) }
                guard sent > 0 else { throw Failure() }
                rest = rest.dropFirst(sent)
            }
        }

        private func receive(_ count: Int) throws -> Data {
            guard (0...4_000_000).contains(count) else { throw Failure() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while data.count < count {
                let got = recv(socket, &buffer, min(buffer.count, count - data.count), 0)
                guard got > 0 else { throw Failure() }
                data.append(contentsOf: buffer[0..<got])
            }
            return data
        }
    }
}
