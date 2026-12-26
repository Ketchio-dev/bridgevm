import Foundation

/// How a typed string reaches the guest on the VMM's keyboard (input.ctl).
///
/// A USB keyboard sends keys, not characters, so it can type printable ASCII only; anything else goes through the
/// guest clipboard as base64(UTF-8) and a paste. Mixed text goes there whole: split over both, the guest could
/// reorder it.
struct HvfTextInputPlan: Equatable {
    /// The `KEY` arguments to send in order: `text-hex:` runs, which the VMM types as on a US keyboard, and chords.
    var keys: [String] = []
    /// base64(UTF-8) of the whole string when it is not all printable ASCII, else nil.
    var clipboardBase64: String?

    /// The VMM rejects a `text-hex:` token longer than 32 bytes.
    static let hidChunkBytes = 32

    /// `keyboard`: Windows' own layout where it differs from a US one (HvfGuestKeyboard).
    static func make(for value: String, keyboard: HvfGuestKeyboard? = nil) -> HvfTextInputPlan {
        if let base64 = clipboardBase64(for: value) { return HvfTextInputPlan(clipboardBase64: base64) }
        var plan = HvfTextInputPlan(), run: [UInt8] = []
        func endRun() {
            for start in stride(from: 0, to: run.count, by: hidChunkBytes) {
                plan.keys.append("text-hex:" + run[start..<min(start + hidChunkBytes, run.count)]
                    .map { String(format: "%02x", $0) }.joined())
            }
            run = []
        }
        for byte in value.utf8 {
            guard let place = keyboard?.places[byte] else { run.append(byte); continue }
            if place.key.utf8.count == 1 { run += place.key.utf8 } else { endRun(); plan.keys.append(place.key) }
            if place.dead { run.append(0x20) }
        }
        endRun()
        return plan
    }

    static func needsPasteOnLegacyInput(_ value: String) -> Bool {
        !value.utf8.allSatisfy { (0x20...0x7e).contains($0) }
    }

    /// Shared by immediate delivery and deferred admission without building keys.
    static func clipboardBase64(for value: String) -> String? {
        guard needsPasteOnLegacyInput(value) else { return nil }
        return Data(value.utf8).base64EncodedString()
    }
}

/// Where Windows' keyboard layout has the ASCII characters it does not have where a US keyboard does, as Guest Tools
/// reports it (DescribeKeyboard in scripts/win-assets/bvagent-key-input.cs): " z-y @-ctrl+alt+q ^d`". Saved in vm.json,
/// because the sign-in screen is typed on before Guest Tools runs.
struct HvfGuestKeyboard: Equatable {
    /// `key`: the character a US keyboard types with that key, or a chord. `dead`: Space must follow.
    struct Place: Equatable { var key: String, dead: Bool }
    private(set) var places: [UInt8: Place] = [:]

    /// Guest bytes that become input.ctl lines: only the characters a key or chord name has are taken.
    init(_ description: String) {
        for entry in description.utf8.prefix(4096).split(separator: 0x20) where (3...40).contains(entry.count) {
            let bytes = Array(entry), key = bytes[2...]
            guard bytes.allSatisfy({ (0x21...0x7e).contains($0) }), [0x2d, 0x64].contains(bytes[1]), // - or d
                  key.count == 1 || key.allSatisfy({ (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2b })
            else { continue }
            places[bytes[0]] = Place(key: String(decoding: key, as: UTF8.self), dead: bytes[1] == 0x64)
        }
    }

    /// The report in a run.log line, `BVINPUT_LAYOUT <id> <base64>`. Its ID does not matter: any answer is this Windows'.
    static func reported(_ line: String) -> String? {
        let fields = line.split(separator: " ")
        guard fields.count == 3, fields[0] == "BVINPUT_LAYOUT", fields[2].utf8.count <= 8192,
              let data = Data(base64Encoded: String(fields[2])) else { return nil }
        return String(data: data, encoding: .ascii)
    }
}
