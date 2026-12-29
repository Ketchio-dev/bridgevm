/// Owns each pressed button's release until its mouse-up; the view cancels it when its window or focus goes
/// (FBLayerView.releaseGuestInputForFocusLoss).
@MainActor
final class HvfPointerCapture {
    private var pendingReleases: [Int: () -> Void] = [:]
    var hasPress: Bool { !pendingReleases.isEmpty }

    func arm(button: Int = 0, release: @escaping () -> Void) { pendingReleases[button] = release }

    func isArmed(button: Int) -> Bool { pendingReleases[button] != nil }

    func updateRelease(_ release: @escaping () -> Void, button: Int = 0) {
        if pendingReleases[button] != nil { pendingReleases[button] = release }
    }

    func disarm(button: Int? = nil) {
        if let button { pendingReleases.removeValue(forKey: button) }
        else { pendingReleases.removeAll() }
    }

    func keepOnly(buttons: Int) {
        pendingReleases = pendingReleases.filter { buttons & (1 << $0.key) != 0 }
    }

    func cancel() {
        let releases = pendingReleases.sorted { $0.key < $1.key }.map(\.value)
        disarm()
        for release in releases { release() }
    }
}
