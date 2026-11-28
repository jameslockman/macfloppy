import Foundation
import Security

public enum DeviceService {
    public static let name = "com.jameslockman.MacFloppy.device-helper"
    public static let plist = name + ".plist"

    public static func signingRequirement(identifier: String) throws -> String {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else {
            throw MediaError.message("Cannot inspect the device service's code signature.")
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            throw MediaError.message("Cannot inspect the device service's static signature.")
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let values = information as? [String: Any],
              let team = values[kSecCodeInfoTeamIdentifier as String] as? String,
              team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw MediaError.message("Physical floppy access requires a developer-signed app and helper.")
        }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    }
}

@objc public protocol FloppyDeviceService {
    func capture(_ device: String, reply: @escaping (Data?, String?, String?) -> Void)
    func save(_ token: String, image: Data, reply: @escaping (String?) -> Void)
    func writeWithoutBackup(_ device: String, image: Data, reply: @escaping (String?) -> Void)
}
