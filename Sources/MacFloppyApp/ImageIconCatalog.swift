import Foundation
import ImageIO
import UniformTypeIdentifiers
import HFSCore

struct ImageIconCatalog: Sendable {
    var icons: [UInt32: Data]
    var diagnostics: [UInt32: String]
    var thumbnailIDs: Set<UInt32> = []

    init(volume: HFSVolume) {
        let classic = ClassicIconCatalog(volume: volume)
        icons = classic.icons
        diagnostics = classic.diagnostics
        for entry in volume.entries where !entry.isDirectory && entry.dataSize > 0 {
            do {
                let data = try volume.data(for: entry)
                guard let source = CGImageSourceCreateWithData(data as CFData,
                    [kCGImageSourceShouldCache: false] as CFDictionary),
                    let type = CGImageSourceGetType(source),
                    let contentType = UTType(type as String), contentType.conforms(to: .image) else { continue }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 64,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                    diagnostics[entry.id] = "Could not decode an image thumbnail for \(entry.name)."
                    continue
                }
                let output = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
                    diagnostics[entry.id] = "Could not create an image thumbnail for \(entry.name)."
                    continue
                }
                CGImageDestinationAddImage(destination, thumbnail, nil)
                guard CGImageDestinationFinalize(destination) else {
                    diagnostics[entry.id] = "Could not encode an image thumbnail for \(entry.name)."
                    continue
                }
                icons[entry.id] = output as Data
                thumbnailIDs.insert(entry.id)
            } catch {
                diagnostics[entry.id] = "Could not read \(entry.name) for an image thumbnail: \(error)"
            }
        }
    }
}
