import Foundation
import Darwin
import HFSCore
import FloppyIO

let usage = """
MacFloppy - classic HFS, MFS, Pascal and Lisa OS disk images
  macfloppy inspect IMAGE
  macfloppy list IMAGE
  macfloppy extract IMAGE NEW_DIRECTORY
  macfloppy fork IMAGE CNID data|resource NEW_FILE
  macfloppy replace-fork IMAGE CNID data|resource REPLACEMENT NEW_IMAGE
  macfloppy capture --device /dev/diskN --output NEW_IMAGE
  macfloppy restore IMAGE --device /dev/diskN --confirm-erase /dev/diskN --backup NEW_BACKUP

Images may be raw or uncompressed Disk Copy 4.2 classic HFS or 400K/800K MFS (not HFS+/partitioned images).
Tagged 400K Disk Copy 4.2 Lisa OS 2 and 3 images support inspect, list and raw extraction only.
Tagged Twiggy Disk Copy images containing Lisa OS 1 support inspect, list and raw extraction only.
Pascal filesystem images support inspect, list and raw extraction only.
MFS supports listing, export, and fork replacement with resizing; its displayed IDs are synthetic, not MFS file numbers.
replace-fork writes a NEW image in the original format; HFS requires identical fork length.
Disk Copy images with sector tags are read-only. restore accepts RAW images only.
restore ERASES an unmounted external removable 1.44 MB USB disk, with mandatory backup
and read-back verification. No device writes occur without the exact confirmation.
Standard USB drives cannot read Macintosh 400K/800K GCR disks.
"""

func url(_ path: String) -> URL { URL(fileURLWithPath: path) }

func parseFork(_ value: String) throws -> HFSFork {
    switch value {
    case "data": return .data
    case "resource": return .resource
    default: throw MediaError.message("Fork must be data or resource")
    }
}

func parseID(_ value: String) throws -> UInt32 {
    guard let id = UInt32(value) else { throw MediaError.message("CNID must be an unsigned integer") }
    return id
}

func run(_ arguments: [String]) throws {
    guard let command = arguments.first else { print(usage); return }
    if command == "--help" || command == "help" { print(usage); return }
    if command == "capture" {
        guard arguments.count == 5, arguments[1] == "--device", arguments[3] == "--output" else {
            throw MediaError.message(usage)
        }
        try MediaIO.capture(device: arguments[2], to: url(arguments[4]))
        print("Captured 1,474,560 bytes to \(arguments[4]); source was opened read-only.")
        return
    }
    if command == "restore" {
        guard arguments.count == 8, arguments[2] == "--device",
              arguments[4] == "--confirm-erase", arguments[6] == "--backup" else {
            throw MediaError.message(usage)
        }
        try MediaIO.restore(image: url(arguments[1]), device: arguments[3],
                            confirmation: arguments[5], backup: url(arguments[7]))
        print("Restored and verified \(arguments[3]). Original backup: \(arguments[7])")
        return
    }
    let expected = ["inspect": 2, "list": 2, "extract": 3, "fork": 5, "replace-fork": 6]
    guard let count = expected[command], arguments.count == count else { throw MediaError.message(usage) }
    let image = try MediaIO.readImage(url(arguments[1]))
    let inspection = try DiskImageInspection(data: image)
    let readOnly: (any ReadOnlyDiskVolume)?
    if LisaVolume.recognizes(image) {
        readOnly = try LisaVolume(data: image)
    } else if PascalVolume.recognizes(image) {
        readOnly = try PascalVolume(data: image)
    } else {
        readOnly = nil
    }
    if let disk = readOnly {
        for warning in disk.warnings {
            FileHandle.standardError.write(Data("Warning: \(warning)\n".utf8))
        }
        switch command {
        case "inspect":
            print("\(disk.formatDescription): \(disk.name)")
            print("\(inspection.format.rawValue); read-only; \(disk.entries.count) entries")
        case "list":
            for entry in disk.entries {
                let record: [String: Any] = ["id": entry.id, "parentID": entry.parentID, "name": entry.name,
                                            "directory": entry.isDirectory, "dataBytes": entry.size]
                let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
                FileHandle.standardOutput.write(data + Data([10]))
            }
        case "extract":
            try ReadOnlyExport.export(disk, to: url(arguments[2]))
            print("Extracted raw file bytes to \(arguments[2]).")
        default:
            throw MediaError.message("\(disk.formatDescription) images are read-only and do not have Macintosh forks.")
        }
        return
    }
    if !inspection.hasMacintoshSignature {
        let detail = inspection.hasData ? "Disk contains data" : "Disk sector data is blank"
        if command == "inspect" {
            print("\(inspection.format.rawValue): \(detail); no supported filesystem was recognized.")
            return
        }
        throw MediaError.message("\(detail), but no supported filesystem was recognized; no files can be displayed or extracted.")
    }
    let volume = try HFSVolume(data: image)
    if volume.fileSystem == .hfs && !volume.cleanlyUnmounted {
        FileHandle.standardError.write(Data("Warning: volume was not cleanly unmounted; recovery reads only.\n".utf8))
    }
    switch command {
    case "inspect":
        print("\(volume.fileSystem == .hfs ? "Classic HFS" : "MFS"): \(volume.volumeName)")
        print("Image format: \(volume.imageFormat.rawValue)")
        print("\(volume.entries.count - 1) entries; allocation blocks \(volume.totalAllocationBlocks) x \(volume.allocationBlockSize) bytes; \(volume.freeAllocationBlocks) free")
        if volume.fileSystem == .mfs { print("Read-only MFS; clean-unmount status is not available.") }
        else { print("Cleanly unmounted: \(volume.cleanlyUnmounted)") }
    case "list":
        for entry in volume.entries {
            // JSON escapes control characters and preserves names unambiguously.
            let record: [String: Any] = ["id": entry.id, "parentID": entry.parentID, "name": entry.name,
                                        "directory": entry.isDirectory, "dataBytes": entry.dataSize,
                                        "resourceBytes": entry.resourceSize]
            let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
            FileHandle.standardOutput.write(data + Data([10]))
        }
    case "extract":
        try HFSExport.export(volume, to: url(arguments[2]))
        print("Extracted data/resource forks, FinderInfo and dates to \(arguments[2]).")
    case "fork":
        let entry = try volume.entry(id: parseID(arguments[2]))
        try MediaIO.create(volume.data(for: entry, fork: parseFork(arguments[3])), at: url(arguments[4]))
    case "replace-fork":
        let replacement = try MediaIO.readFile(url(arguments[4]))
        let fork = try parseFork(arguments[3])
        let staged = try volume.replacingFork(id: parseID(arguments[2]), fork: fork, with: replacement)
        let data = fork == .resource ? try HFSVolume(data: staged).synchronizingFinderDesktop(after: volume) : staged
        try MediaIO.create(data, at: url(arguments[5]))
        print("Created \(arguments[5]); original image and other fork are unchanged.")
    default: throw MediaError.message(usage)
    }
}

do {
    try run(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data("macfloppy: \(error)\n".utf8))
    exit(1)
}
