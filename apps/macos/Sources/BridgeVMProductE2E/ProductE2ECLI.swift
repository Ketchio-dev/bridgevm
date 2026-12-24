import Foundation

/// `MODE --request FILE --result FILE`, as the live-gate launchers pass them.
struct ProductE2ECLI {
    enum Mode: String {
        case isoInstall = "--windows-product-e2e", installedDiskImport = "--windows-import-product-e2e"
    }
    let mode: Mode
    let request: URL
    let result: URL

    static func parse(_ arguments: [String]) throws -> ProductE2ECLI {
        guard arguments.count == 5, let mode = Mode(rawValue: arguments[0]), arguments[1] == "--request",
              arguments[3] == "--result", arguments[2].hasPrefix("/"), arguments[4].hasPrefix("/") else {
            throw T17Blocker(code: "invalid-request", detail: "usage: --windows[-import]-product-e2e --request FILE --result FILE")
        }
        // T17ResultWriter never writes over an existing result; find out before the lane runs.
        guard !FileManager.default.fileExists(atPath: arguments[4]) else {
            throw T17Blocker(code: "invalid-request", detail: "result output already exists")
        }
        return ProductE2ECLI(mode: mode, request: URL(fileURLWithPath: arguments[2]), result: URL(fileURLWithPath: arguments[4]))
    }
}
