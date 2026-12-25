import Foundation

/// The drivers a user chose instead of the download. Create refuses the usual mistakes here;
/// stage-hvf-windows-guest-payload.sh checks every file, hash and signature at Start.
enum HvfWindowsOwnDrivers {
    static let notAManifest = "This file isn’t a BridgeVM driver manifest. Choose the manifest that came with the drivers, or leave both fields empty to download them."

    static func problem(_ drivers: HvfWindowsDriverPayloadFetch.Prepared) -> String? {
        guard VMLibrary.isReadableDirectory(drivers.payloadDirectory) else {
            return "BridgeVM can’t open the driver folder. Choose it again, or leave both fields empty to download the drivers."
        }
        guard VMLibrary.isReadableRegularFile(drivers.manifestPath),
              let text = try? String(contentsOfFile: drivers.manifestPath, encoding: .utf8) else { return notAManifest }
        let records = Set(text.split(whereSeparator: \.isNewline))
        guard records.contains("schema\tbridgevm-windows-guest-payload-v1") else { return notAManifest }
        return records.contains("architecture\tarm64") ? nil
            : "These drivers aren’t for Windows on Arm. Choose ARM64 drivers, or leave both fields empty to download them."
    }
}
