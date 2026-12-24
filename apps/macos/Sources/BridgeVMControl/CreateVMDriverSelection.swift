import Foundation

struct CreateVMDriverSelection {
    enum Status: Equatable { case idle, preparing, prepared, manual, failed(String) }

    private(set) var payloadPath = ""
    private(set) var manifestPath = ""
    private(set) var status: Status = .idle
    private(set) var fetchInFlight = false
    /// The download's percent while it runs; nil while the cached archive is unpacked.
    private(set) var downloadPercent: Int?
    /// The folder and manifest rows sit in a collapsed group that opens for a path the user chose
    /// and after a failed download.
    var showsOwnDrivers = false

    var ready: Bool { status != .preparing && !payloadPath.isEmpty && !manifestPath.isEmpty }

    /// A partial manual selection can survive a failed automatic download.
    var missingInputHint: String? {
        guard !ready, status != .preparing else { return nil }
        if !payloadPath.isEmpty { return "Choose the SHA-256 manifest to continue." }
        if !manifestPath.isEmpty { return "Choose the driver folder to continue." }
        return showsOwnDrivers ? "Download drivers or choose a folder and manifest." : "Choose Download Drivers to continue."
    }

    /// The form's fields. A field that writes back what it already shows chooses nothing.
    var payload: String {
        get { payloadPath }
        set { if newValue != payloadPath { choosePayload(newValue) } }
    }
    var manifest: String {
        get { manifestPath }
        set { if newValue != manifestPath { chooseManifest(newValue) } }
    }

    mutating func choosePayload(_ path: String) {
        payloadPath = path
        status = .manual
        showsOwnDrivers = true
    }

    mutating func chooseManifest(_ path: String) {
        manifestPath = path
        status = .manual
        showsOwnDrivers = true
    }

    mutating func beginFetch() -> Bool {
        guard !fetchInFlight else { return false }
        fetchInFlight = true
        status = .preparing
        downloadPercent = nil
        return true
    }

    /// Each update hops to the main actor on its own; one that arrives late never moves it back.
    mutating func showDownload(_ percent: Int) {
        guard fetchInFlight else { return }
        downloadPercent = max(percent, downloadPercent ?? 0)
    }

    mutating func finishFetch(_ result: Result<HvfWindowsDriverPayloadFetch.Prepared, Error>) {
        fetchInFlight = false
        downloadPercent = nil
        guard status == .preparing else { return }
        switch result {
        case .success(let prepared):
            payloadPath = prepared.payloadDirectory
            manifestPath = prepared.manifestPath
            status = .prepared
        case .failure(let error):
            let message = (error as? HvfWindowsDriverPayloadFetch.Failure)?.message
                ?? "Couldn’t prepare the drivers. Try again."
            status = .failed(message)
            showsOwnDrivers = true
        }
    }
}
