import Foundation
import Darwin

enum ControlCommandDispatch {
    static func validateOrExit(arguments: [String]) {
        if arguments.first == "--check-windows-edition" {
            exit(HvfWindowsEdition.matches(arguments) ? 0 : 1)
        }
        if arguments.first == "--vtpm-lifecycle" {
            exit(VTPMLifecycleCommand.run(arguments: Array(arguments.dropFirst())))
        }
        if arguments.first == "--cli" {
            HvfHelperProcess.forwardsCancelSignals = true
            exit(NativeCLI.run(arguments: Array(arguments.dropFirst())))
        }
        BridgeVMControlLaunchOptions.validateOrExit(arguments: arguments)
    }
}
