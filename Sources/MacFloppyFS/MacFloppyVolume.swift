import Darwin
import Foundation
import FSKit
import HFSCore

final class MacFloppyItem: FSItem {
    let entry: HFSEntry
    let owner: UUID

    init(entry: HFSEntry, owner: UUID) {
        self.entry = entry
        self.owner = owner
        super.init()
    }
}

final class MacFloppyVolume: FSVolume, FSVolume.Operations,
                            FSVolume.ReadWriteOperations, FSVolume.OpenCloseOperations,
                            FSVolume.XattrOperations, FSVolume.RenameOperations,
                            FSVolume.PreallocateOperations {
    private enum State { case loaded, active, mounted, unloaded }
    private let lock = NSLock()
    private var state = State.loaded
    private let core: HFSVolume
    private let device: FSBlockDeviceResource
    private let owner = UUID()
    private var items: [UInt32: MacFloppyItem] = [:]
    private var children: [UInt32: [MacFloppyItem]] = [:]
    private let requestedReadOnly: Bool
    weak var fileSystem: MacFloppyFileSystem?

    init(core: HFSVolume, device: FSBlockDeviceResource,
         identifier: FSVolume.Identifier, requestedReadOnly: Bool) throws {
        try Self.validateNames(core.entries)
        self.core = core
        self.device = device
        self.requestedReadOnly = requestedReadOnly
        super.init(volumeID: identifier, volumeName: FSFileName(string: core.volumeName))
        for entry in core.entries {
            let item = MacFloppyItem(entry: entry, owner: owner)
            items[entry.id] = item
            if entry.id != 2 { children[entry.parentID, default: []].append(item) }
        }
        for id in Array(children.keys) {
            children[id]?.sort { $0.entry.id < $1.entry.id }
        }
    }

    var maximumLinkCount: Int { 1 }
    // FSKit receives UTF-8 names: one Mac Roman byte can expand to three bytes.
    var maximumNameLength: Int { 93 }
    var restrictsOwnershipChanges: Bool { true }
    var truncatesLongNames: Bool { false }
    var maximumXattrSize: Int { 1_474_560 }
    var maximumFileSize: UInt64 { 1_474_560 }

    @available(macOS 26.4, *)
    var requestedMountOptions: FSVolume.MountOptions { .readOnly }

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let capabilities = FSVolume.SupportedCapabilities()
        capabilities.supportsPersistentObjectIDs = true
        capabilities.supportsHiddenFiles = true
        capabilities.supportsFastStatFS = true
        capabilities.doesNotSupportSettingFilePermissions = true
        capabilities.doesNotSupportImmutableFiles = true
        capabilities.caseFormat = .insensitiveCasePreserving
        return capabilities
    }

    var volumeStatistics: FSStatFSResult {
        let statistics = FSStatFSResult(fileSystemTypeName: "macfloppy")
        statistics.blockSize = core.allocationBlockSize
        statistics.ioSize = 65_536
        statistics.totalBlocks = UInt64(core.totalAllocationBlocks)
        statistics.freeBlocks = UInt64(core.freeAllocationBlocks)
        statistics.availableBlocks = 0
        statistics.usedBlocks = statistics.totalBlocks - statistics.freeBlocks
        statistics.totalBytes = statistics.totalBlocks * UInt64(core.allocationBlockSize)
        statistics.freeBytes = statistics.freeBlocks * UInt64(core.allocationBlockSize)
        statistics.availableBytes = 0
        statistics.usedBytes = statistics.totalBytes - statistics.freeBytes
        statistics.totalFiles = UInt64(core.entries.count)
        statistics.freeFiles = 0
        return statistics
    }

    func activate(options: FSTaskOptions, replyHandler: @escaping (FSItem?, Error?) -> Void) {
        let result: Result<FSItem, Error> = lock.withLock {
            guard !device.isRevoked, state != .unloaded else { return .failure(POSIXError(.ENXIO)) }
            guard state == .loaded else { return .failure(POSIXError(.EBUSY)) }
            guard let root = items[2] else { return .failure(POSIXError(.EIO)) }
            state = .active
            return .success(root)
        }
        switch result {
        case .success(let root):
            fileSystem?.updateStatus(for: self)
            replyHandler(root, nil)
        case .failure(let error): replyHandler(nil, error)
        }
    }

    func deactivate(options: FSDeactivateOptions, replyHandler: @escaping (Error?) -> Void) {
        let error: Error? = lock.withLock {
            guard state != .unloaded else { return POSIXError(.ENXIO) }
            guard state != .mounted || options.contains(.force) else { return POSIXError(.EBUSY) }
            state = .loaded
            return nil
        }
        if error == nil { fileSystem?.updateStatus(for: self) }
        replyHandler(error)
    }

    func mount(options: FSTaskOptions, replyHandler: @escaping (Error?) -> Void) {
        let error: Error? = lock.withLock {
            guard !device.isRevoked, state != .unloaded else { return POSIXError(.ENXIO) }
            guard state == .active else { return POSIXError(.EBUSY) }
            if #unavailable(macOS 26.4), !requestedReadOnly { return POSIXError(.EROFS) }
            state = .mounted
            return nil
        }
        replyHandler(error)
    }

    func unmount(replyHandler: @escaping () -> Void) {
        lock.withLock { if state == .mounted { state = .active } }
        replyHandler()
    }

    func synchronize(flags: FSSyncFlags, replyHandler: @escaping (Error?) -> Void) {
        // No dirty buffers exist, and flushing the block resource would be a write.
        replyHandler(lock.withLock { liveError() })
    }

    func reclaimItem(_ item: FSItem, replyHandler: @escaping (Error?) -> Void) {
        // Items only retain immutable catalog metadata; there are no file handles to close.
        replyHandler((try? owned(item)) == nil ? POSIXError(.EINVAL) : nil)
    }

    func lookupItem(named name: FSFileName, inDirectory directory: FSItem,
                    replyHandler: @escaping (FSItem?, FSFileName?, Error?) -> Void) {
        let result: Result<(MacFloppyItem, String), Error> = lock.withLock {
            do {
                try requireLive()
                let parent = try owned(directory)
                guard parent.entry.isDirectory else { throw POSIXError(.ENOTDIR) }
                guard let string = name.string else { throw POSIXError(.EILSEQ) }
                guard !string.contains("/") else { throw POSIXError(.EINVAL) }
                if string == "." { return .success((parent, ".")) }
                if string == ".." {
                    guard let result = items[parent.entry.id == 2 ? 2 : parent.entry.parentID] else {
                        throw POSIXError(.EIO)
                    }
                    return .success((result, ".."))
                }
                let key = try Self.nameKey(string.replacingOccurrences(of: ":", with: "/"))
                guard let child = children[parent.entry.id]?.first(where: {
                    (try? Self.nameKey($0.entry.name)) == key
                }) else { throw POSIXError(.ENOENT) }
                return .success((child, Self.visibleName(child.entry)))
            } catch { return .failure(error) }
        }
        switch result {
        case .success(let (item, canonical)): replyHandler(item, FSFileName(string: canonical), nil)
        case .failure(let error): replyHandler(nil, nil, error)
        }
    }

    func getAttributes(_ request: FSItem.GetAttributesRequest, of item: FSItem,
                       replyHandler: @escaping (FSItem.Attributes?, Error?) -> Void) {
        let result: Result<FSItem.Attributes, Error> = lock.withLock {
            do {
                try requireLive()
                return .success(attributes(try owned(item).entry))
            } catch { return .failure(error) }
        }
        switch result {
        case .success(let value): replyHandler(value, nil)
        case .failure(let error): replyHandler(nil, error)
        }
    }

    func enumerateDirectory(_ directory: FSItem, startingAt cookie: FSDirectoryCookie,
                            verifier: FSDirectoryVerifier, attributes request: FSItem.GetAttributesRequest?,
                            packer: FSDirectoryEntryPacker,
                            replyHandler: @escaping (FSDirectoryVerifier, Error?) -> Void) {
        let error: Error? = lock.withLock {
            do {
                try requireLive()
                let parent = try owned(directory)
                guard parent.entry.isDirectory else { throw POSIXError(.ENOTDIR) }
                var entries: [(String, MacFloppyItem)] = []
                if request == nil {
                    guard let ancestor = items[parent.entry.id == 2 ? 2 : parent.entry.parentID] else {
                        throw POSIXError(.EIO)
                    }
                    entries = [(".", parent), ("..", ancestor)]
                }
                entries += (children[parent.entry.id] ?? []).map { (Self.visibleName($0.entry), $0) }
                guard (verifier == .initial || verifier.rawValue == 1),
                      cookie.rawValue <= UInt64(entries.count) else {
                    throw NSError(domain: NSPOSIXErrorDomain,
                                  code: FSError.Code.invalidDirectoryCookie.rawValue)
                }
                for index in Int(cookie.rawValue)..<entries.count {
                    let (name, item) = entries[index]
                    if !packer.packEntry(name: FSFileName(string: name),
                                         itemType: item.entry.isDirectory ? .directory : .file,
                                         itemID: FSItem.Identifier(rawValue: UInt64(item.entry.id))!,
                                         nextCookie: FSDirectoryCookie(rawValue: UInt64(index + 1)),
                                         attributes: request == nil ? nil : attributes(item.entry)) {
                        break
                    }
                }
                return nil
            } catch { return error }
        }
        replyHandler(FSDirectoryVerifier(rawValue: 1), error)
    }

    func read(from item: FSItem, at offset: off_t, length: Int,
              into buffer: FSMutableFileDataBuffer,
              replyHandler: @escaping (Int, Error?) -> Void) {
        let result: Result<Int, Error> = lock.withLock {
            do {
                try requireLive()
                let entry = try owned(item).entry
                guard !entry.isDirectory else { throw POSIXError(.EISDIR) }
                guard offset >= 0, length >= 0, length <= buffer.length else { throw POSIXError(.EINVAL) }
                guard offset < entry.dataSize, length > 0 else { return .success(0) }
                let start = Int(offset)
                let count = min(length, entry.dataSize - start)
                let data = try core.data(for: entry)
                guard data.count == entry.dataSize else { throw POSIXError(.EIO) }
                buffer.withUnsafeMutableBytes { destination in
                    data.withUnsafeBytes { source in
                        destination.baseAddress!.copyMemory(from: source.baseAddress!.advanced(by: start),
                                                            byteCount: count)
                    }
                }
                return .success(count)
            } catch let error as POSIXError { return .failure(error) }
            catch { return .failure(POSIXError(.EIO)) }
        }
        switch result {
        case .success(let count): replyHandler(count, nil)
        case .failure(let error): replyHandler(0, error)
        }
    }

    func openItem(_ item: FSItem, modes: FSVolume.OpenModes, replyHandler: @escaping (Error?) -> Void) {
        let error: Error? = lock.withLock {
            do {
                try requireLive()
                _ = try owned(item)
                return modes.contains(.write) ? POSIXError(.EROFS) : nil
            } catch { return error }
        }
        replyHandler(error)
    }

    func closeItem(_ item: FSItem, modes: FSVolume.OpenModes, replyHandler: @escaping (Error?) -> Void) {
        replyHandler((try? owned(item)) == nil ? POSIXError(.EINVAL) : nil)
    }

    func supportedXattrNames(for item: FSItem) -> [FSFileName] {
        guard let entry = try? owned(item).entry else { return [] }
        var names = ["com.apple.FinderInfo"]
        if !entry.isDirectory, entry.resourceSize > 0 { names.append("com.apple.ResourceFork") }
        return names.map { FSFileName(string: $0) }
    }

    func listXattrs(of item: FSItem, replyHandler: @escaping ([FSFileName]?, Error?) -> Void) {
        let error: Error? = lock.withLock {
            do { try requireLive(); _ = try owned(item); return nil }
            catch { return error }
        }
        replyHandler(error == nil ? supportedXattrNames(for: item) : nil, error)
    }

    func getXattr(named name: FSFileName, of item: FSItem,
                  replyHandler: @escaping (Data?, Error?) -> Void) {
        let result: Result<Data, Error> = lock.withLock {
            do {
                try requireLive()
                let entry = try owned(item).entry
                switch name.string {
                case "com.apple.FinderInfo":
                    guard entry.finderInfo.count == 32 else { throw POSIXError(.EIO) }
                    return .success(entry.finderInfo)
                case "com.apple.ResourceFork":
                    guard !entry.isDirectory, entry.resourceSize > 0 else { throw POSIXError(.ENOATTR) }
                    return .success(try core.data(for: entry, fork: .resource))
                default: throw POSIXError(.ENOATTR)
                }
            } catch let error as POSIXError { return .failure(error) }
            catch { return .failure(POSIXError(.EIO)) }
        }
        switch result {
        case .success(let data): replyHandler(data, nil)
        case .failure(let error): replyHandler(nil, error)
        }
    }

    func write(contents: Data, to item: FSItem, at offset: off_t,
               replyHandler: @escaping (Int, Error?) -> Void) {
        replyHandler(0, POSIXError(.EROFS))
    }

    func preallocateSpace(for item: FSItem, at offset: off_t, length: Int,
                          flags: FSVolume.PreallocateFlags,
                          replyHandler: @escaping (Int, Error?) -> Void) {
        replyHandler(0, POSIXError(.EROFS))
    }

    func setVolumeName(_ name: FSFileName, replyHandler: @escaping (FSFileName?, Error?) -> Void) {
        replyHandler(nil, POSIXError(.EROFS))
    }

    func setAttributes(_ attributes: FSItem.SetAttributesRequest, on item: FSItem,
                       replyHandler: @escaping (FSItem.Attributes?, Error?) -> Void) {
        replyHandler(nil, POSIXError(.EROFS))
    }

    func setXattr(named name: FSFileName, to value: Data?, on item: FSItem,
                  policy: FSVolume.SetXattrPolicy, replyHandler: @escaping (Error?) -> Void) {
        replyHandler(POSIXError(.EROFS))
    }

    func createItem(named name: FSFileName, type: FSItem.ItemType, inDirectory directory: FSItem,
                    attributes: FSItem.SetAttributesRequest,
                    replyHandler: @escaping (FSItem?, FSFileName?, Error?) -> Void) {
        replyHandler(nil, nil, POSIXError(.EROFS))
    }

    func createSymbolicLink(named name: FSFileName, inDirectory directory: FSItem,
                            attributes: FSItem.SetAttributesRequest, linkContents: FSFileName,
                            replyHandler: @escaping (FSItem?, FSFileName?, Error?) -> Void) {
        replyHandler(nil, nil, POSIXError(.EROFS))
    }

    func createLink(to item: FSItem, named name: FSFileName, inDirectory directory: FSItem,
                    replyHandler: @escaping (FSFileName?, Error?) -> Void) {
        replyHandler(nil, POSIXError(.EROFS))
    }

    func readSymbolicLink(_ item: FSItem, replyHandler: @escaping (FSFileName?, Error?) -> Void) {
        replyHandler(nil, POSIXError(.EINVAL))
    }

    func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName,
                    to destinationName: FSFileName, inDirectory destinationDirectory: FSItem,
                    overItem: FSItem?, replyHandler: @escaping (FSFileName?, Error?) -> Void) {
        replyHandler(nil, POSIXError(.EROFS))
    }

    func removeItem(_ item: FSItem, named name: FSFileName, fromDirectory directory: FSItem,
                    replyHandler: @escaping (Error?) -> Void) {
        replyHandler(POSIXError(.EROFS))
    }

    func invalidate() -> Bool {
        lock.withLock {
            guard state == .loaded || device.isRevoked else { return false }
            state = .unloaded
            return true
        }
    }

    var isActive: Bool {
        lock.withLock { state == .active || state == .mounted }
    }

    private func liveError() -> Error? {
        device.isRevoked || (state != .active && state != .mounted) ? POSIXError(.ENXIO) : nil
    }

    private func requireLive() throws {
        if let error = liveError() { throw error }
    }

    private func owned(_ item: FSItem) throws -> MacFloppyItem {
        guard let item = item as? MacFloppyItem, item.owner == owner,
              items[item.entry.id] === item else { throw POSIXError(.EINVAL) }
        return item
    }

    private func attributes(_ entry: HFSEntry) -> FSItem.Attributes {
        let value = FSItem.Attributes()
        value.type = entry.isDirectory ? .directory : .file
        value.mode = entry.isDirectory ? 0o555 : 0o444
        value.uid = getuid()
        value.gid = getgid()
        value.linkCount = entry.isDirectory ? UInt32(2 + (children[entry.id] ?? []).filter {
            $0.entry.isDirectory
        }.count) : 1
        value.size = entry.isDirectory ? 0 : UInt64(entry.dataSize)
        value.fileID = FSItem.Identifier(rawValue: UInt64(entry.id))!
        value.parentID = FSItem.Identifier(rawValue: UInt64(entry.parentID))!
        value.supportsLimitedXAttrs = true
        value.inhibitKernelOffloadedIO = true
        if entry.finderInfo.count == 32 {
            value.flags = entry.finderInfo[8] & 0x40 != 0 ? UInt32(UF_HIDDEN) : 0
        }
        value.birthTime = Self.timestamp(entry.createdAt)
        value.modifyTime = Self.timestamp(entry.modifiedAt)
        return value
    }

    private static func timestamp(_ date: Date) -> timespec {
        let seconds = floor(date.timeIntervalSince1970)
        return timespec(tv_sec: Int(seconds),
                        tv_nsec: Int((date.timeIntervalSince1970 - seconds) * 1_000_000_000))
    }

    private static func visibleName(_ entry: HFSEntry) -> String {
        entry.name.replacingOccurrences(of: "/", with: ":")
    }

    static func validateNames(_ entries: [HFSEntry]) throws {
        var seen: [UInt32: Set<[UInt8]>] = [:]
        for entry in entries where entry.id != 2 {
            guard entry.name != ".", entry.name != ".." else {
                throw HFSError.unsupported("HFS dot names cannot be exposed as POSIX directory entries")
            }
            let key = try nameKey(entry.name)
            guard seen[entry.parentID, default: []].insert(key).inserted else {
                throw HFSError.invalid("ambiguous case-insensitive HFS catalog names")
            }
        }
    }

    private static func nameKey(_ name: String) throws -> [UInt8] {
        guard let roman = name.precomposedStringWithCanonicalMapping.data(using: .macOSRoman),
              !roman.isEmpty, roman.count <= 31, !roman.contains(0) else {
            throw POSIXError(.ENOENT)
        }
        // Equivalence classes of classic HFS RelString, not Unicode case folding
        // (which would incorrectly equate names such as "ß" and "ss").
        let equivalents: [UInt8: UInt8] = [
            0x8a: 0x80, 0x8c: 0x81, 0x8d: 0x82, 0x8e: 0x83,
            0x96: 0x84, 0x9a: 0x85, 0x9f: 0x86, 0xbe: 0xae,
            0xbf: 0xaf, 0xca: 0x20, 0xcb: 0x88, 0xcc: 0x8b,
            0xcd: 0x9b, 0xcf: 0xce
        ]
        return roman.map { byte in
            if (0x61...0x7a).contains(byte) { return byte - 0x20 }
            return equivalents[byte] ?? byte
        }
    }
}
