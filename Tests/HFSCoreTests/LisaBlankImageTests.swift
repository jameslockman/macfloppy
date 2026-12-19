import XCTest
@testable import HFSCore

final class LisaBlankImageTests: XCTestCase {
    func testBlankLisaImagesHaveVersionedDesktopAndSystemFiles() throws {
        for version in [LisaBlankImageVersion.os2, .os3] {
            let image = try LisaBlankImage.make(version: version, name: "Untitled")
            XCTAssertTrue(LisaVolume.recognizes(image))

            let volume = try LisaVolume(data: image)
            XCTAssertEqual(volume.version, version.rawValue)
            XCTAssertEqual(volume.name, "Untitled")
            XCTAssertEqual(volume.entries.map(\.name).sorted(),
                           ["{!CATALOG}", "{!CATALOG}$R", "{!SaveDesktop}"].sorted())
            XCTAssertEqual(volume.entries.map(\.size).sorted(), [14, 512, 2560])

            let desktop = try XCTUnwrap(try LisaDesktopVolume(volume: volume))
            XCTAssertEqual(Set(desktop.entries.map(\.name)),
                           Set(["Clipboard", "Diskette", "Wastebasket", "Empty Folders"]))
            XCTAssertNotNil(desktop.diskEntryID)
        }
    }

    func testBlankLisaImageRejectsUnrepresentableVolumeNames() {
        XCTAssertThrowsError(try LisaBlankImage.make(version: .os2, name: ""))
        XCTAssertThrowsError(try LisaBlankImage.make(version: .os3, name: String(repeating: "A", count: 33)))
        XCTAssertThrowsError(try LisaBlankImage.make(version: .os2, name: "Snowman ☃"))
    }
}
