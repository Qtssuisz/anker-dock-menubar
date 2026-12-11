import Foundation
import IOKit

struct MonitorInput: Equatable {
    let value: UInt16

    func name(for display: DockDisplay) -> String {
        switch value {
        case 0x0f: "DP1"
        case 0x10: "DP2"
        case 0x11: "HDMI1"
        case 0x12: "HDMI2"
        case 0x1a where ["XG27UCG", "XG27UCS"].contains(display.name): "USB-C"
        case 0x1b: "USB-C"
        default: String(format: "0x%02X", value)
        }
    }

    static let standard = [0x0f, 0x10, 0x11, 0x12, 0x1b].map { Self(value: $0) }
}

struct MonitorControls: Equatable {
    var brightness: Int?
    let maximum: Int?
    var input: UInt16?
    var availableInputs: [MonitorInput]?
}

enum MonitorInputCache {
    static func read(_ edid: Data) -> [MonitorInput]? {
        guard let key = key(for: edid), let values = UserDefaults.standard.array(forKey: key) as? [Int]
        else { return nil }
        return values.compactMap { UInt16(exactly: $0).map { MonitorInput(value: $0) } }
    }

    static func save(_ inputs: [MonitorInput], for edid: Data) {
        guard let key = key(for: edid) else { return }
        UserDefaults.standard.set(inputs.map { Int($0.value) }, forKey: key)
    }

    private static func key(for edid: Data) -> String? {
        guard edid.count >= 128 else { return nil }
        let bytes = Array(edid.prefix(128))
        let serialDescriptor = [54, 72, 90, 108].first { offset in
            bytes[offset..<offset + 4].elementsEqual([0, 0, 0, 0xff])
        }
        let textSerial = serialDescriptor.flatMap { offset in
            String(bytes: bytes[offset + 5..<offset + 18].prefix { $0 != 0 && $0 != 0x0a }, encoding: .ascii)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let numericSerial = Array(bytes[12..<16])
        let serial: String
        if let textSerial, !textSerial.isEmpty {
            serial = textSerial
        } else if Set(numericSerial).count > 1 {
            serial = numericSerial.map { String(format: "%02x", $0) }.joined()
        } else {
            return nil
        }
        let model = bytes[8..<12].map { String(format: "%02x", $0) }.joined()
        return "DDCInputs.v1.\(model).\(serial)"
    }
}

enum MonitorDDC {
    static func read(_ display: DockDisplay, knownInputs: [MonitorInput]? = nil,
                     queryCapabilities: Bool = true) -> MonitorControls? {
        guard let edid = display.edid, let channel = channel(for: edid) else { return nil }
        let brightness = channel.get(0x10).flatMap {
            $0.max > 0 && $0.value <= $0.max ? $0 : nil
        }
        let input = channel.get(0x60)?.value
        guard brightness != nil || input != nil else { return nil }
        return MonitorControls(brightness: brightness.map { Int($0.value) },
                               maximum: brightness.map { Int($0.max) },
                               input: input, availableInputs: knownInputs ??
                                (input == nil || !queryCapabilities ? nil : channel.inputCapabilities()))
    }

    static func capabilities(_ display: DockDisplay) -> [MonitorInput]? {
        display.edid.flatMap { channel(for: $0)?.inputCapabilities() }
    }

    static func setBrightness(_ value: Int, on display: DockDisplay) -> Bool {
        guard let edid = display.edid, let channel = channel(for: edid),
              let setting = channel.get(0x10), value >= 0, value <= Int(setting.max) else { return false }
        guard channel.set(0x10, value: UInt16(value), repeatWrite: true) else { return false }
        Thread.sleep(forTimeInterval: 0.15)
        return channel.get(0x10)?.value == UInt16(value)
    }

    static func setInput(_ input: MonitorInput, on display: DockDisplay) -> Bool {
        guard let edid = display.edid, let channel = channel(for: edid),
              let previous = channel.get(0x60)?.value else { return false }
        return previous == input.value || channel.set(0x60, value: input.value)
    }

    private static func channel(for edid: Data) -> DDCChannel? {
        guard edid.count >= 128 else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("DCPAVServiceProxy"), &iterator) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }
        var matches: [DDCChannel] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard IORegistryEntryCreateCFProperty(entry, "Location" as CFString,
                        kCFAllocatorDefault, 0)?.takeRetainedValue() as? String == "External",
                  let service = IOAVServiceCreateWithService(kCFAllocatorDefault, entry) else { continue }
            let channel = DDCChannel(service: service)
            if let actual = channel.read(address: 0x50, offset: 0, length: 128),
               actual.elementsEqual(edid.prefix(128)) {
                matches.append(channel)
            }
        }
        return matches.count == 1 ? matches.first : nil
    }
}

private struct DDCChannel {
    let service: CFTypeRef

    func get(_ code: UInt8) -> (max: UInt16, value: UInt16)? {
        for _ in 0..<4 {
            guard var reply = request([0x01, code], length: 12),
                  reply[0] == 0x6e, reply[1] == 0x88 || reply[1] == 0x51,
                  reply[2] == 0x02, reply[4] == code else { continue }
            reply[1] = 0x88
            guard reply.prefix(11).reduce(0x50, ^) == 0 else { continue }
            guard reply[3] == 0 else { return nil }
            return (word(reply[6], reply[7]), word(reply[8], reply[9]))
        }
        return nil
    }

    func set(_ code: UInt8, value: UInt16, repeatWrite: Bool = false) -> Bool {
        let payload = [0x03, code, UInt8(value >> 8), UInt8(truncatingIfNeeded: value)]
        return send(payload) && (!repeatWrite || send(payload))
    }

    func inputCapabilities() -> [MonitorInput]? {
        var bytes: [UInt8] = []
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        // A bounded number of chunks prevents a malformed capabilities stream from looping.
        for _ in 0..<48 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            let offset = UInt16(bytes.count)
            guard let chunk = capabilitiesChunk(offset) else { return nil }
            bytes.append(contentsOf: chunk.prefix(while: { $0 != 0 }))
            if chunk.isEmpty || chunk.contains(0) {
                return inputCodes(in: String(decoding: bytes, as: UTF8.self))
            }
        }
        return nil
    }

    private func capabilitiesChunk(_ offset: UInt16) -> ArraySlice<UInt8>? {
        for _ in 0..<3 {
            guard let response = request([0xf3, UInt8(offset >> 8), UInt8(truncatingIfNeeded: offset)],
                                         length: 38),
                  response[0] == 0x6e, response[1] & 0x80 != 0, response[2] == 0xe3,
                  word(response[3], response[4]) == offset else { continue }
            let end = Int(response[1] & 0x7f) + 2
            guard end >= 5, end < response.count,
                  response.prefix(end + 1).reduce(0x50, ^) == 0 else { continue }
            return response[5..<end]
        }
        return nil
    }

    private func inputCodes(in capabilities: String) -> [MonitorInput]? {
        guard let vcp = capabilities.range(of: #"\bvcp\s*\("#, options: [.regularExpression, .caseInsensitive])
        else { return nil }
        var depth = 1
        let list = capabilities[vcp.upperBound...].prefix { char in
            if char == "(" { depth += 1 }
            if char == ")" { depth -= 1 }
            return depth > 0
        }
        guard let feature = list.range(of: #"(?<![a-f0-9])60\s*\([^()]*\)"#,
                                       options: [.regularExpression, .caseInsensitive]),
              let start = list[feature].firstIndex(of: "(") else { return [] }
        let values = list[feature].suffix(from: list.index(after: start)).dropLast()
            .split(whereSeparator: \.isWhitespace)
        var seen: Set<UInt16> = []
        return values.compactMap { token in
            guard let value = UInt16(token, radix: 16), seen.insert(value).inserted else { return nil }
            return MonitorInput(value: value)
        }
    }

    private func request(_ payload: [UInt8], length: Int) -> [UInt8]? {
        guard send(payload), send(payload) else { return nil }
        Thread.sleep(forTimeInterval: 0.06)
        return read(address: 0x37, offset: 0x51, length: length)
    }

    private func send(_ payload: [UInt8]) -> Bool {
        var buffer = [0x80 | UInt8(payload.count)] + payload
        buffer.append(buffer.reduce(0x6e ^ 0x51, ^))
        Thread.sleep(forTimeInterval: 0.02)
        return buffer.withUnsafeMutableBytes {
            IOAVServiceWriteI2C(service, 0x37, 0x51, $0.baseAddress, UInt32($0.count)) == kIOReturnSuccess
        }
    }

    func read(address: UInt32, offset: UInt32, length: Int) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: length)
        let success = buffer.withUnsafeMutableBytes {
            IOAVServiceReadI2C(service, address, offset, $0.baseAddress, UInt32($0.count)) == kIOReturnSuccess
        }
        return success ? buffer : nil
    }

    private func word(_ high: UInt8, _ low: UInt8) -> UInt16 {
        UInt16(high) << 8 | UInt16(low)
    }
}
