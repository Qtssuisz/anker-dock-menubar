import AppKit
import CoreGraphics
import IOKit

private typealias Record = [String: Any]

struct DockDisplay: Equatable {
    let name: String
    let pixels: String?
    let refresh: String?
    let edid: Data?
}

struct DockSnapshot: Equatable {
    let name: String
    let mode: String
    let speed: String?
    let serial: String?
    let serialIsInterfaceLabel: Bool
    let usbVersion: String?
    let thunderboltFirmware: String?
    let displays: [DockDisplay]?
    let usbDevices: [String]?
    let usbSession: Int?

    static func read(previous: DockSnapshot? = nil) throws -> DockSnapshot? {
        let data = try command("/usr/sbin/system_profiler", ["-json", "-timeout", "8",
                                                           "SPThunderboltDataType", "SPDisplaysDataType"])
        guard let report = try JSONSerialization.jsonObject(with: data) as? Record,
              let buses = report["SPThunderboltDataType"] as? [Record], !buses.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let usb = USBTopology.read()
        let verifiedSerial = usb.flatMap { topology in
            if let previous, topology.session != nil, topology.session == previous.usbSession,
               !previous.serialIsInterfaceLabel {
                return previous.serial
            }
            return topology.readOfficialSerial()
        }
        for bus in buses {
            guard let dock = descendants(bus, key: "_items").first(where: {
                ($0["vendor_id_key"] as? String)?.lowercased() == "0x291a" &&
                ($0["device_id_key"] as? String)?.lowercased() == "0x83b5"
            }) else { continue }

            let upstream = dock["receptacle_upstream_ambiguous_tag"] as? Record
                ?? dock["receptacle_upstream_tag"] as? Record
            let port = (bus["receptacle_1_tag"] as? Record)?["receptacle_id_key"] as? String
            let mode = dock["mode_key"] as? String
            let modeNames = ["usb_four_v2": "TB5 / USB4 v2", "usb_four": "USB4",
                             "thunderbolt_three": "Thunderbolt 3"]
            return DockSnapshot(name: dock["device_name_key"] as? String ?? "Anker Prime Docking Station",
                                mode: mode.flatMap { modeNames[$0] } ?? mode ?? "未知",
                                speed: upstream?["current_speed_key"] as? String,
                                serial: verifiedSerial ?? usb?.interfaceLabel,
                                serialIsInterfaceLabel: verifiedSerial == nil,
                                usbVersion: usb?.version,
                                thunderboltFirmware: dock["switch_version_key"] as? String,
                                displays: (dock["route_string_key"] as? String == "1")
                                    ? displayRows(report, port: port) : nil,
                                usbDevices: usb?.devices, usbSession: usb?.session)
        }

        // The management interface can enumerate when the upstream link is USB-only.
        guard let usb else { return nil }
        return DockSnapshot(name: "Anker Prime Docking Station (A83B5)", mode: "USB",
                            speed: nil, serial: verifiedSerial ?? usb.interfaceLabel,
                            serialIsInterfaceLabel: verifiedSerial == nil,
                            usbVersion: usb.version, thunderboltFirmware: nil,
                            displays: nil, usbDevices: usb.devices, usbSession: usb.session)
    }

    private static func displayRows(_ report: Record, port: String?) -> [DockDisplay]? {
        guard let port = port.flatMap(Int.init),
              let adapters = registryProperties("IOPortTransportStateDisplayPort"),
              let gpus = report["SPDisplaysDataType"] as? [Record] else { return nil }
        let screens = gpus.flatMap { $0["spdisplays_ndrvs"] as? [Record] ?? [] }
        return adapters.compactMap { adapter in
            guard adapter["ParentBuiltInPortNumber"] as? Int == port,
                  adapter["ParentBuiltInPortTypeDescription"] as? String == "USB-C",
                  adapter["Tunneled"] as? Bool == true, adapter["Active"] as? Bool == true,
                  let product = adapter["ProductID"] as? Int,
                  let edid = adapter["EDID"] as? Data, edid.count >= 12 else { return nil }

            let vendor = Int(edid[8]) << 8 | Int(edid[9])
            let serial = adapter["SerialNumber"] as? Int
            let matches = screens.filter {
                hex($0["_spdisplays_display-product-id"]) == product &&
                    hex($0["_spdisplays_display-vendor-id"]) == vendor &&
                    (serial == nil || hex($0["_spdisplays_display-serial-number"]) == serial)
            }
            let name = adapter["ProductName"] as? String ?? "显示器"
            guard matches.count == 1, let screen = matches.first else {
                return DockDisplay(name: name, pixels: nil, refresh: nil, edid: edid)
            }
            let displayID = (screen["_spdisplays_displayID"] as? String).flatMap(UInt32.init)
            let mode = displayID.flatMap { CGDisplayCopyDisplayMode($0) }
            let pixels = screen["_spdisplays_pixels"] as? String
            let refresh = mode?.refreshRate ?? 0
            let reportedRefresh = (screen["_spdisplays_resolution"] as? String)?
                .components(separatedBy: " @ ").dropFirst().first
            return DockDisplay(name: name, pixels: pixels,
                               refresh: refresh > 0 ? String(format: "%g Hz", refresh) : reportedRefresh,
                               edid: edid)
        }.sorted { $0.name < $1.name }
    }
}

private struct USBTopology {
    let interfaceLabel: String?
    let version: String?
    let devices: [String]
    let session: Int?

    func readOfficialSerial() -> String? {
        let directory = URL(fileURLWithPath: "/Applications/AnkerDockManager.app/Contents/Resources/tools/A83B5/VIA_Tool")
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: directory.appendingPathComponent("ConsoleTool").path) else { return nil }
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: scratch, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: scratch) }
            // VIA writes a debug log next to its executable. Keep it outside the installed app.
            for file in ["ConsoleTool", "Setting.ini"] {
                try fm.copyItem(at: directory.appendingPathComponent(file),
                                to: scratch.appendingPathComponent(file))
            }
            let data = try command(scratch.appendingPathComponent("ConsoleTool").path, ["/CKSN"],
                                   directory: scratch, timeout: 4)
            let output = String(decoding: data, as: UTF8.self)
            let serial = output.components(separatedBy: "Information_in_flash:")
                .dropFirst().first?.split(whereSeparator: \.isWhitespace).first.map(String.init)
            guard !output.contains("DeviceNotFound"), let serial,
                  serial.range(of: "^[A-Za-z0-9]{8,32}$", options: .regularExpression) != nil,
                  interfaceLabel.map({ serial.hasPrefix($0) }) ?? true else { return nil }
            return serial
        } catch {
            return nil
        }
    }

    static func read() -> USBTopology? {
        guard let data = try? command("/usr/sbin/ioreg", ["-a", "-l", "-p", "IOUSB"]),
              let root = (try? PropertyListSerialization.propertyList(from: data,
                            options: [], format: nil)) as? Record else { return nil }

        let key = "IORegistryEntryChildren"
        let controllers = root[key] as? [Record] ?? []
        let matches = controllers.flatMap { controller -> [(Record, Record)] in
            let nodes = descendants(controller, key: key)
            // The VIA Billboard interface carries bcdDevice and a serial-like label.
            return nodes.filter { isAnker($0) && ($0["bcdDevice"] as? Int ?? 0) > 0 }
                .map { (controller, $0) }
        }
        guard matches.count == 1, let (controller, billboard) = matches.first else { return nil }
        let nodes = descendants(controller, key: key)
        let tunnelHubs = (controller[key] as? [Record] ?? []).filter {
            hasIDs($0, vendor: 0x8087, product: 0x5787)
        }
        let usb2Hub = nodes.first { node in
            hasIDs(node, vendor: 0x2109, product: 0x2822) &&
                (node[key] as? [Record] ?? []).contains { isAnker($0) }
        }
        let hubs = [usb2Hub].compactMap { $0 } + (tunnelHubs.count == 1 ? tunnelHubs : [])
        let devices = hubs.flatMap { descendants($0, key: key) }.compactMap { node -> String? in
            guard !isAnker(node), node["bDeviceClass"] as? Int != 9,
                  let name = node["USB Product Name"] as? String else { return nil }
            return name
        }.sorted()
        let interface = registryProperties("IOUSBHostInterface")?.first {
            isAnker($0) && $0["bInterfaceClass"] as? Int == 17 &&
                $0["locationID"] as? Int == billboard["locationID"] as? Int
        }
        let version = (billboard["bcdDevice"] as? Int).map { value in
            let minor = String(value & 0xff, radix: 16, uppercase: true)
            let suffix = minor.hasSuffix("0") ? String(minor.dropLast()) : minor
            return "\(String(value >> 8, radix: 16, uppercase: true)).\(suffix.isEmpty ? "0" : suffix)"
        }
        return USBTopology(interfaceLabel: interface?["kUSBString"] as? String,
                           version: version, devices: devices, session: billboard["sessionID"] as? Int)
    }

    private static func isAnker(_ node: Record) -> Bool {
        hasIDs(node, vendor: 0x291a, product: 0x83b5)
    }

    private static func hasIDs(_ node: Record, vendor: Int, product: Int) -> Bool {
        node["idVendor"] as? Int == vendor && node["idProduct"] as? Int == product
    }
}

private func command(_ executable: String, _ arguments: [String], directory: URL? = nil,
                     timeout: Double? = nil) throws -> Data {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let expiry = timeout.map { seconds in
        let task = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: task)
        return task
    }
    defer { expiry?.cancel() }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    // VIA returns 1 for a successful /CKSN on this build.
    guard process.terminationReason == .exit,
          process.terminationStatus == 0 || (arguments == ["/CKSN"] && process.terminationStatus == 1)
    else { throw CocoaError(.fileReadUnknown) }
    return data
}

private func descendants(_ node: Record, key: String) -> [Record] {
    let children = node[key] as? [Record] ?? []
    return children.flatMap { [$0] + descendants($0, key: key) }
}

private func hex(_ value: Any?) -> Int? {
    (value as? String).flatMap { Int($0, radix: 16) }
}

private func registryProperties(_ className: String) -> [Record]? {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator)
            == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(iterator) }
    var results: [Record] = []
    while case let service = IOIteratorNext(iterator), service != 0 {
        var properties: Unmanaged<CFMutableDictionary>?
        if IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0)
            == KERN_SUCCESS, let record = properties?.takeRetainedValue() as? Record {
            results.append(record)
        }
        IOObjectRelease(service)
    }
    return results
}
