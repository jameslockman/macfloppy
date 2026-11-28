import CryptoKit
import Darwin
import Foundation
import FSKit
import HFSCore

/// FSKit grants access to the block resource; this extension never opens /dev itself.
final class MacFloppyFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations {
    private let lock = NSLock()
    private var loadedResource: FSBlockDeviceResource?
    private var loadedVolume: MacFloppyVolume?

    func probeResource(resource: FSResource,
                       replyHandler: @escaping (FSProbeResult?, Error?) -> Void) {
        guard let device = resource as? FSBlockDeviceResource else {
            replyHandler(.notRecognized, nil)
            return
        }
        do {
            let snapshot = try Self.snapshot(device)
            let core = try HFSVolume(data: snapshot)
            try MacFloppyVolume.validateNames(core.entries)
            replyHandler(.usableButLimited(name: core.volumeName,
                                           containerID: Self.identifier(snapshot)), nil)
        } catch let error as HFSError {
            switch error {
            case .unsupported:
                replyHandler(.notRecognized, nil)
            default:
                replyHandler(nil, NSError(domain: FSKitErrorDomain,
                                          code: FSError.Code.resourceDamaged.rawValue,
                                          userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]))
            }
        } catch {
            replyHandler(nil, error)
        }
    }

    func loadResource(resource: FSResource, options: FSTaskOptions,
                      replyHandler: @escaping (FSVolume?, Error?) -> Void) {
        guard let device = resource as? FSBlockDeviceResource else {
            replyHandler(nil, POSIXError(.ENOTSUP))
            return
        }
        guard !options.taskOptions.contains("-f") else {
            replyHandler(nil, POSIXError(.ENOTSUP))
            return
        }
        let requestedReadOnly = options.taskOptions.contains("--rdonly")
        // Before 26.4 a module cannot request MNT_RDONLY itself.
        if #unavailable(macOS 26.4), !requestedReadOnly {
            replyHandler(nil, POSIXError(.EROFS))
            return
        }
        let result: Result<MacFloppyVolume, Error> = lock.withLock {
            guard loadedResource == nil else { return .failure(POSIXError(.EBUSY)) }
            do {
                let snapshot = try Self.snapshot(device)
                let core = try HFSVolume(data: snapshot)
                let volume = try MacFloppyVolume(core: core, device: device,
                                                identifier: Self.identifier(snapshot).volumeIdentifier,
                                                requestedReadOnly: requestedReadOnly)
                volume.fileSystem = self
                loadedResource = device
                loadedVolume = volume
                containerStatus = .ready
                return .success(volume)
            } catch {
                containerStatus = .notReady(status: error as NSError)
                return .failure(error)
            }
        }
        switch result {
        case .success(let volume): replyHandler(volume, nil)
        case .failure(let error): replyHandler(nil, error)
        }
    }

    func unloadResource(resource: FSResource, options: FSTaskOptions,
                        replyHandler: @escaping (Error?) -> Void) {
        let error: Error? = lock.withLock {
            guard let device = resource as? FSBlockDeviceResource,
                  let current = loadedResource, current.bsdName == device.bsdName,
                  let volume = loadedVolume else { return POSIXError(.EINVAL) }
            guard volume.invalidate() else { return POSIXError(.EBUSY) }
            loadedResource = nil
            loadedVolume = nil
            containerStatus = .notReady(status: POSIXError(.ENXIO) as NSError)
            return nil
        }
        replyHandler(error)
    }

    override func wipe(_ resource: FSBlockDeviceResource,
                       completionHandler: @escaping (Error?) -> Void) {
        completionHandler(POSIXError(.EROFS))
    }

    func updateStatus(for volume: MacFloppyVolume) {
        lock.withLock {
            if loadedVolume === volume {
                containerStatus = volume.isActive ? .active : .ready
            }
        }
    }

    private static func identifier(_ snapshot: Data) -> FSContainerIdentifier {
        var hash = SHA256()
        hash.update(data: Data("MacFloppy classic HFS snapshot v1".utf8))
        hash.update(data: snapshot)
        let bytes = Array(hash.finalize().prefix(16))
        let uuid = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3],
                               bytes[4], bytes[5], bytes[6], bytes[7],
                               bytes[8], bytes[9], bytes[10], bytes[11],
                               bytes[12], bytes[13], bytes[14], bytes[15]))
        return FSContainerIdentifier(uuid: uuid)
    }

    private static func snapshot(_ device: FSBlockDeviceResource) throws -> Data {
        guard !device.isRevoked else { throw POSIXError(.ENXIO) }
        // Deliberately refuse hard disks and non-HD floppy geometries.
        let size = 1_474_560
        let physical = device.physicalBlockSize
        guard device.blockSize == 512, device.blockCount == UInt64(size / 512),
              physical > 0, physical <= 65_536,
              physical.nonzeroBitCount == 1, UInt64(size) % physical == 0 else {
            throw HFSError.unsupported("FSKit supports only raw 1,474,560-byte HD floppy block resources")
        }
        var image = Data(count: size)
        try image.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < size {
                guard !device.isRevoked else { throw POSIXError(.ENXIO) }
                let length = min(65_536, size - offset)
                let destination = UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<(offset + length)])
                let count = try device.read(into: destination, startingAt: off_t(offset), length: length)
                guard count > 0, count <= length, UInt64(count) % physical == 0 else {
                    throw POSIXError(.EIO)
                }
                offset += count
            }
        }
        return image
    }
}
