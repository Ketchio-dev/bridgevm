import SwiftUI

struct LibraryOperationAlerts: ViewModifier {
    @ObservedObject var library: LibraryModel

    func body(content: Content) -> some View {
        content
            // The VM is gone; only its vTPM key could not be archived. Never presented as a deletion failure.
            .settingAlert("VM Deleted", $library.deletionWarning)
            .settingAlert("Couldn’t Delete VM", $library.deletionError)
            .settingAlert("Couldn’t Duplicate VM", $library.cloneError)
            .settingAlert("Couldn’t Move VM", $library.moveError)
            .settingAlert("VM Action Unavailable", $library.operationError)
            .alert("VM Settings Reloaded", isPresented: $library.showsSettingsReloadNotice) {
                Button("OK") { }
            } message: {
                Text("Your change was saved. This VM’s settings also changed on disk, so make any other unsaved changes again.")
            }
    }
}
