import Foundation
import FloppyIO
import Darwin

final class DeviceSession: NSObject, FloppyDeviceService {
    private var snapshots: [String: (device: String, image: Data)] = [:]
    private let lock = NSLock()

    func capture(_ device: String, reply: @escaping (Data?, String?, String?) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        do {
            guard snapshots.count < 8 else {
                throw MediaError.message("Close a physical disk window before opening another.")
            }
            let image = try MediaIO.readFloppy(device: device)
            let token = UUID().uuidString
            snapshots[token] = (device, image)
            reply(image, token, nil)
        } catch { reply(nil, nil, String(describing: error)) }
    }

    func save(_ token: String, image: Data, reply: @escaping (String?) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        do {
            guard let snapshot = snapshots[token] else {
                throw MediaError.message("Physical snapshot expired. Reinsert the disk or save an image.")
            }
            try MediaIO.saveFloppy(image, device: snapshot.device, original: snapshot.image)
            snapshots[token] = (snapshot.device, image)
            reply(nil)
        } catch { reply(String(describing: error)) }
    }

    func writeWithoutBackup(_ device: String, image: Data, reply: @escaping (String?) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        do {
            try MediaIO.writeFloppyWithoutBackup(image, device: device)
            reply(nil)
        } catch { reply(String(describing: error)) }
    }

}

final class Listener: NSObject, NSXPCListenerDelegate {
    let requirement: String
    init(requirement: String) { self.requirement = requirement }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier != 0 else { return false }
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: FloppyDeviceService.self)
        connection.exportedObject = DeviceSession()
        connection.resume()
        return true
    }
}

do {
    guard geteuid() == 0 else { throw MediaError.message("Device helper must be launched by ServiceManagement.") }
    let delegate = Listener(requirement: try DeviceService.signingRequirement(identifier: "com.jameslockman.MacFloppy"))
    let listener = NSXPCListener(machServiceName: DeviceService.name)
    listener.delegate = delegate
    listener.resume()
    RunLoop.current.run()
} catch {
    FileHandle.standardError.write(Data("MacFloppy device helper: \(error)\n".utf8))
    exit(1)
}
