import SwiftUI
@main
@MainActor
enum BridgeVMControlMain {
    static func main() {
        NativeRuntimeAppOwner.prepareOrExit(arguments: Array(CommandLine.arguments.dropFirst()))
        BridgeVMControlApp.main()
    }
}
