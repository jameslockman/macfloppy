import Foundation
import Darwin
import HFSCore

private enum ImageSave {
    static func saveCopy(_ image: Data, to output: URL, validate: (Data) throws -> Void) throws {
        guard output.isFileURL else { throw MediaError.message("Output must be a local file URL") }
        try validate(image)
        try MediaIO.create(image, at: output)
        guard try MediaIO.readImage(output) == image else {
            throw MediaError.message("Saved copy read-back failed; inspect the output before using it.")
        }
    }

    /// Replaces a regular image file only when it still contains the last loaded/saved bytes.
    static func save(_ image: Data, to output: URL, replacing expected: Data,
                     validate: (Data) throws -> Void) throws {
        guard output.isFileURL else { throw MediaError.message("Output must be a local file URL") }
        try validate(image)
        guard access(output.path, W_OK) == 0 else { throw MediaIO.posix("image is not writable") }
        let fd = open(output.path, O_RDONLY | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK)
        guard fd >= 0 else { throw MediaIO.posix("lock image for saving") }
        defer { close(fd) }
        var original = stat()
        guard fstat(fd, &original) == 0 else { throw MediaIO.posix("inspect image before saving") }
        guard original.st_mode & S_IFMT == S_IFREG, original.st_nlink == 1,
              original.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0,
              original.st_size == expected.count,
              try MediaIO.read(fd, count: expected.count) == expected else {
            throw MediaError.message("Image changed, is locked, or is not a single regular file. Save As a new copy instead.")
        }

        let temporary = output.deletingLastPathComponent()
            .appendingPathComponent(".MacFloppy-Save-\(UUID()).img")
        try MediaIO.create(image, at: temporary)
        do {
            let temporaryFD = open(temporary.path, O_RDWR | O_NOFOLLOW)
            guard temporaryFD >= 0 else { throw MediaIO.posix("open temporary image") }
            defer { close(temporaryFD) }
            guard fcopyfile(fd, temporaryFD, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)) == 0 else {
                throw MediaIO.posix("preserve image file attributes")
            }
            guard chmod(temporary.path, original.st_mode & 0o777) == 0 else {
                throw MediaIO.posix("preserve image permissions")
            }
            guard fsync(temporaryFD) == 0 else { throw MediaIO.posix("flush temporary image") }
            guard try MediaIO.readImage(temporary) == image else {
                throw MediaError.message("Temporary image read-back failed; original unchanged.")
            }
            var current = stat()
            var opened = stat()
            guard lstat(output.path, &current) == 0, fstat(fd, &opened) == 0 else {
                throw MediaIO.posix("recheck image before saving")
            }
            guard current.st_dev == original.st_dev, current.st_ino == original.st_ino,
                  current.st_mode == original.st_mode, current.st_flags == original.st_flags,
                  current.st_nlink == 1, opened.st_size == original.st_size,
                  opened.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
                  opened.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
                  opened.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
                  opened.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec,
                  try MediaIO.read(fd, count: expected.count) == expected else {
                throw MediaError.message("Image changed during saving. Original not replaced; Save As a new copy instead.")
            }
            guard rename(temporary.path, output.path) == 0 else {
                throw MediaIO.posix("atomically replace image")
            }
        } catch {
            let failure = error
            if unlink(temporary.path) != 0 {
                throw MediaError.message("\(failure); failed to remove temporary image \(temporary.path)")
            }
            throw failure
        }
        guard try MediaIO.readImage(output) == image else {
            throw MediaError.message("Image was replaced, but saved read-back failed. Pending edits retained; inspect the output.")
        }
    }
}

public enum HFSImageSave {
    public static func saveCopy(_ image: Data, to output: URL) throws {
        try ImageSave.saveCopy(image, to: output) { _ = try HFSVolume(data: $0) }
    }

    public static func save(_ image: Data, to output: URL, replacing expected: Data) throws {
        try ImageSave.save(image, to: output, replacing: expected) { _ = try HFSVolume(data: $0) }
    }
}

public enum LisaImageSave {
    private static func validate(_ image: Data) throws {
        let volume = try LisaVolume(data: image)
        guard [2, 3].contains(volume.version), try LisaDesktopVolume(volume: volume) != nil else {
            throw LisaError.unsupported("saving requires a Lisa OS 2 or 3 Office Desktop image")
        }
    }

    public static func saveDeserializedCopy(_ image: Data, to output: URL) throws -> LisaDeserializationReport {
        let result = try LisaApplicationDiskDeserializer.deserialize(image)
        try ImageSave.saveCopy(result.image, to: output) {
            try LisaApplicationDiskDeserializer.validateDeserialized($0)
        }
        return result.report
    }

    public static func saveCopy(_ image: Data, to output: URL) throws {
        try ImageSave.saveCopy(image, to: output, validate: validate)
    }

    public static func save(_ image: Data, to output: URL, replacing expected: Data) throws {
        try ImageSave.save(image, to: output, replacing: expected, validate: validate)
    }
}

public enum PascalImageSave {
    private static func validate(_ image: Data) throws {
        let volume = try PascalVolume(data: image)
        guard volume.supportsEditing else {
            throw PascalError.invalid("tagged Pascal images remain read-only")
        }
    }

    public static func saveCopy(_ image: Data, to output: URL) throws {
        try ImageSave.saveCopy(image, to: output, validate: validate)
    }

    public static func save(_ image: Data, to output: URL, replacing expected: Data) throws {
        try ImageSave.save(image, to: output, replacing: expected, validate: validate)
    }
}
