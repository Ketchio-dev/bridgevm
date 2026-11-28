import XCTest
@testable import BridgeVMControl

final class Experimental3DOptInPolicyTests: XCTestCase {
    func testThreeDIsOffUntilTheVMOptsIn() {
        let config = HvfEngineView.defaultConfig()
        XCTAssertFalse(config.virtioGpu3d)
        XCTAssertFalse(config.wrapperArguments().contains("--virtio-gpu-3d"))
    }

    func testTheSavedThreeDChoiceStartsVenusAt1050() throws {
        let config = VMConfig(
            id: "lab", name: "Lab", displayName: "Lab", backendKind: "hvf-engine",
            bootMode: "windows-hvf", bundlePath: "/tmp/lab.bridgevm",
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "",
            sshUser: "", leasesPath: "", guestName: "lab",
            displayWidth: 1280, displayHeight: 800, installPending: false,
            diskPath: "/tmp/lab.raw", memMiB: 4096, cpuCount: 4,
            networkEnabled: true, experimental3DAllowed: true, virtioDisplayDriverInstalled: true)

        let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(config))
        XCTAssertTrue(launch.virtioGpu3d)
        XCTAssertFalse(launch.virtioGpu2d, "one device at 1050: the 3D one")
        let runner = launch.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p", ownedRuntime: true)
        for args in [runner, launch.wrapperArguments()] {
            XCTAssertTrue(args.contains("--virtio-gpu-3d"))
            XCTAssertEqual(args.firstIndex(of: "--virtio-gpu-device-id").map { args[$0 + 1] }, "1050")
            XCTAssertFalse(args.contains("--virtio-gpu"))
            // Venus is the runtime's 3D protocol; nothing asks for VirGL or a command trace.
            XCTAssertFalse(args.contains("virgl"))
            XCTAssertFalse(args.contains("--gpu-trace"))
            XCTAssertFalse(args.contains("--gpu-trace-protocol"))
        }
    }
}
