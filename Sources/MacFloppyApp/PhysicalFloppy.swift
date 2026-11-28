import AppKit
import DiskArbitration
import ServiceManagement
import FloppyIO
import IOKit

@MainActor
protocol PhysicalFloppyAccess: AnyObject {
    func capture(device: String) async throws -> (image: Data, token: String)
    func save(token: String, image: Data) async throws
    func writeWithoutBackup(device: String, image: Data) async throws
}

final class DeviceReply<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) { self.continuation = continuation }

    func finish(_ result: Result<Value, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }

    func errorHandler(context: String) -> @Sendable (Error) -> Void {
        { [self] error in
            finish(.failure(MediaError.message("\(context) \(error)")))
        }
    }
}

extension DeviceReply where Value == (image: Data, token: String) {
    func captureHandler() -> @Sendable (Data?, String?, String?) -> Void {
        { [self] image, token, error in
            if let error { finish(.failure(MediaError.message(error))) }
            else if let image, let token { finish(.success((image, token))) }
            else { finish(.failure(MediaError.message("Helper returned an incomplete floppy snapshot."))) }
        }
    }
}

extension DeviceReply where Value == Void {
    func writeHandler() -> @Sendable (String?) -> Void {
        { [self] error in
            if let error { finish(.failure(MediaError.message(error))) }
            else { finish(.success(())) }
        }
    }
}

@MainActor
final class PhysicalFloppyClient: PhysicalFloppyAccess {
    private final class Connection {
        let value: NSXPCConnection
        init(_ value: NSXPCConnection) { self.value = value }
        deinit { value.invalidate() }
    }

    private let owner: Connection
    private var connection: NSXPCConnection { owner.value }

    init() throws {
        owner = Connection(NSXPCConnection(machServiceName: DeviceService.name, options: .privileged))
        connection.setCodeSigningRequirement(try DeviceService.signingRequirement(identifier: DeviceService.name))
        connection.remoteObjectInterface = NSXPCInterface(with: FloppyDeviceService.self)
        connection.resume()
    }

    func capture(device: String) async throws -> (image: Data, token: String) {
        try await withCheckedThrowingContinuation { continuation in
            let reply = DeviceReply(continuation)
            guard let proxy = connection.remoteObjectProxyWithErrorHandler(reply.errorHandler(
                context: "Floppy helper connection failed. Check USB access and reinstall or re-enable the updated helper."
            )) as? FloppyDeviceService else {
                reply.finish(.failure(MediaError.message("Cannot connect to the physical floppy helper.")))
                return
            }
            proxy.capture(device, reply: reply.captureHandler())
            DispatchQueue.global().asyncAfter(deadline: .now() + 180) {
                reply.finish(.failure(MediaError.message("Floppy read timed out. Check the drive and helper approval.")))
            }
        }
    }

    func save(token: String, image: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let reply = DeviceReply(continuation)
            guard let proxy = connection.remoteObjectProxyWithErrorHandler(reply.errorHandler(
                context: "Floppy helper connection failed during disk save; the outcome is unknown and the disk may be partially written. Do not retry until the disk is checked."
            )) as? FloppyDeviceService else {
                reply.finish(.failure(MediaError.message("Cannot connect to the physical floppy helper.")))
                return
            }
            proxy.save(token, image: image, reply: reply.writeHandler())
            DispatchQueue.global().asyncAfter(deadline: .now() + 180) {
                reply.finish(.failure(MediaError.message("Disk save timed out; its outcome is unknown. Do not retry. Keep the backup and check the floppy.")))
            }
        }
    }

    func writeWithoutBackup(device: String, image: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let reply = DeviceReply(continuation)
            guard let proxy = connection.remoteObjectProxyWithErrorHandler(reply.errorHandler(
                context: "Floppy helper connection failed during disk write; the outcome is unknown and the disk may be partially written. Do not retry until the disk is checked. Disable USB access and re-enable it after installing the updated app."
            )) as? FloppyDeviceService else {
                reply.finish(.failure(MediaError.message("Cannot connect to the physical floppy helper.")))
                return
            }
            proxy.writeWithoutBackup(device, image: image, reply: reply.writeHandler())
            DispatchQueue.global().asyncAfter(deadline: .now() + 180) {
                reply.finish(.failure(MediaError.message("Disk write timed out; its outcome is unknown. Do not retry. No backup was created.")))
            }
        }
    }
}

@MainActor
final class FloppyDriveMonitor {
    private var timer: Timer?
    private let changed: (Int) -> Void
    private let failed: (String) -> Void

    init(changed: @escaping (Int) -> Void, failed: @escaping (String) -> Void) {
        self.changed = changed
        self.failed = failed
    }

    static func isFloppyProduct(_ name: String) -> Bool {
        let name = name.uppercased()
        return name.contains("FDC") || name.contains("FLOPPY")
    }

    static func connectedCount() throws -> Int {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else {
            throw MediaError.message("Cannot create USB device matching criteria.")
        }
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard result == KERN_SUCCESS else {
            throw MediaError.message("Cannot enumerate USB devices (IOKit error \(result)).")
        }
        defer { IOObjectRelease(iterator) }
        var count = 0
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            if let product = IORegistryEntryCreateCFProperty(entry, "USB Product Name" as CFString,
                                                              kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
               isFloppyProduct(product) {
                count += 1
            }
            IOObjectRelease(entry)
        }
        return count
    }

    func start() throws {
        guard timer == nil else { return }
        changed(try Self.connectedCount())
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                do { self.changed(try Self.connectedCount()) }
                catch {
                    self.stop()
                    self.changed(0)
                    self.failed(String(describing: error))
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}

@MainActor
final class FloppyMonitor {
    private var session: DASession?
    private var present: Set<String> = []
    let inserted: (String) -> Void
    let removed: (String) -> Void

    init(inserted: @escaping (String) -> Void, removed: @escaping (String) -> Void) {
        self.inserted = inserted
        self.removed = removed
    }

    static func eligible(_ description: [String: Any]) -> Bool {
        // Disk Arbitration omits these fields for some USB FDCs; the helper
        // independently verifies USB/external geometry before opening the device.
        description[kDADiskDescriptionMediaWholeKey as String] as? Bool == true
            && description[kDADiskDescriptionMediaRemovableKey as String] as? Bool == true
            && (description[kDADiskDescriptionDeviceInternalKey as String] == nil
                || description[kDADiskDescriptionDeviceInternalKey as String] as? Bool == false)
            && (description[kDADiskDescriptionDeviceProtocolKey as String] == nil
                || description[kDADiskDescriptionDeviceProtocolKey as String] as? String == "USB")
            && (description[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.intValue == MediaIO.floppySize
            && (description[kDADiskDescriptionDeviceModelKey as String] as? String)?
                .trimmingCharacters(in: .whitespaces).uppercased().contains("FDC") == true
    }

    func observe(device: String, description: [String: Any]) {
        if Self.eligible(description) {
            if present.insert(device).inserted { inserted(device) }
        } else if present.remove(device) != nil {
            removed(device)
        }
    }

    func start() throws {
        guard session == nil else { return }
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            throw MediaError.message("Cannot start physical floppy detection.")
        }
        self.session = session
        let context = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, { disk, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                let monitor = Unmanaged<FloppyMonitor>.fromOpaque(context).takeUnretainedValue()
                guard let description = DADiskCopyDescription(disk) as? [String: Any],
                      FloppyMonitor.eligible(description), let name = DADiskGetBSDName(disk) else { return }
                let device = "/dev/" + String(cString: name)
                monitor.observe(device: device, description: description)
            }
        }, context)
        DARegisterDiskDescriptionChangedCallback(session, nil, nil, { disk, _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                let monitor = Unmanaged<FloppyMonitor>.fromOpaque(context).takeUnretainedValue()
                guard let description = DADiskCopyDescription(disk) as? [String: Any],
                      let name = DADiskGetBSDName(disk) else { return }
                monitor.observe(device: "/dev/" + String(cString: name), description: description)
            }
        }, context)
        DARegisterDiskDisappearedCallback(session, nil, { disk, context in
            guard let context, let name = DADiskGetBSDName(disk) else { return }
            let device = "/dev/" + String(cString: name)
            MainActor.assumeIsolated {
                let monitor = Unmanaged<FloppyMonitor>.fromOpaque(context).takeUnretainedValue()
                if monitor.present.remove(device) != nil { monitor.removed(device) }
            }
        }, context)
        DASessionScheduleWithRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    }

    func stop() {
        guard let session else { return }
        DASessionUnscheduleFromRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        self.session = nil
        present.removeAll()
    }
}
