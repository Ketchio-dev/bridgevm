import SwiftUI

/// What Windows hands to the Mac: print jobs, links and files (HvfGuestPrint, HvfGuestLinks, HvfGuestFiles). Each
/// is saved in vm.json and also changes while Windows runs (HvfHostSettingLiveSave).
struct HvfGuestSharingToggles: View {
    @ObservedObject var session: HvfEngineSession

    var body: some View {
        if session.persistsLibraryPreferences {
            Group {
                Row(title: "Print to Mac", id: "print-to-mac", alert: "Printing settings", isOn: session.printToMacWanted,
                    help: "Windows adds a printer named Mac (BridgeVM). Print to it to open the Mac print dialog.") {
                    session.applyPrintToggle($0).message
                }
                Row(title: "Open Windows links on Mac", id: "guest-links", alert: "Windows link settings", isOn: session.guestLinksWanted,
                    help: "Windows web links can open in your default Mac browser. In Windows Settings, go to Apps > Default apps and choose BridgeVM as your browser.") {
                    session.applyGuestLinksToggle($0).message
                }
                Row(title: "Open Windows files on Mac", id: "guest-files", alert: "Windows file settings", isOn: session.guestFilesWanted,
                    help: "Adds Open on Mac to the menu for files in Windows. In Windows 11, choose Show more options to see it. A file outside the shared folder opens as a copy in your Downloads folder.") {
                    session.applyGuestFilesToggle($0).message
                }
            }
            .disabled(!session.libraryPreferencesEditable && HvfHostSettingLiveSave.liveSlug(session) == nil)
        }
    }

    private struct Row: View {
        let title: String, id: String, alert: String, isOn: Bool, help: String
        let apply: (Bool) -> String?
        @State private var message: String?

        var body: some View {
            Toggle(title, isOn: Binding(get: { isOn }, set: { message = apply($0) }))
                .accessibilityIdentifier("bridgevm.runtime." + id)
                .help(help)
                .settingAlert(alert, $message)
        }
    }
}

struct HvfGuestPrintNoticeView: View {
    @ObservedObject var notice: HvfGuestPrintNotice

    var body: some View {
        if let text = notice.text {
            Label(text, systemImage: "printer").font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("bridgevm.runtime.print-to-mac.notice")
        }
    }
}
