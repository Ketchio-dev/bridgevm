import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfRetinaResolutionTests: XCTestCase {
    private func ownedArguments(_ config: HvfEngineConfig) -> [String] {
        config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p", ownedRuntime: true)
    }

    /// Never set, on and off again: vm.json keeps nil, true and false, the session's request follows
    /// (plain, Retina, points at 100 %), and the launch is the same in all three: only the app applies it.
    /// Offered only with the signed display driver and 3D off.
    func testTheSettingHasThreeSavedStates() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        var saved = fixture.config(); saved.virtioDisplayDriverInstalled = true; fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        func registration() throws -> String { String(decoding: try Data(contentsOf: fixture.registration(saved)), as: UTF8.self) }
        XCTAssertNil(session.config.retinaResolution, "never set")
        XCTAssertNil(session.config.retinaResizeSetting, "plain requests, as before")
        XCTAssertTrue(session.config.offersRetinaResolution)
        let arguments = ownedArguments(session.config), wrapper = session.config.wrapperArguments()

        XCTAssertTrue(session.applyRetinaResolutionToggle(false) == (nil, nil), "off on a never-set VM keeps nil")
        XCTAssertFalse(try registration().contains("retinaResolution"))

        XCTAssertTrue(session.applyRetinaResolutionToggle(true) == (true, nil))
        let latest = library.latestConfiguration(for: saved)
        XCTAssertEqual(latest.retinaResolution, true)
        XCTAssertTrue(library.hvfRuntimeSessions.owns(session, for: latest), "Rebound in place")
        XCTAssertEqual(session.config.retinaResizeSetting, true)
        XCTAssertEqual(ownedArguments(session.config), arguments)
        XCTAssertEqual(session.config.wrapperArguments(), wrapper)

        // Off again is saved as false: Windows may keep the scale Retina mode set.
        XCTAssertTrue(session.applyRetinaResolutionToggle(false) == (false, nil))
        XCTAssertEqual(library.latestConfiguration(for: saved).retinaResolution, false)
        XCTAssertTrue(try registration().contains("retinaResolution"))
        XCTAssertEqual(session.config.retinaResolution, false)
        XCTAssertEqual(session.config.retinaResizeSetting, false, "points at 100 %")
        XCTAssertEqual(ownedArguments(session.config), arguments)
        XCTAssertEqual(session.config.wrapperArguments(), wrapper)
        XCTAssertTrue(session.applyRetinaResolutionToggle(true) == (true, nil), "on again")

        for (current, enabled, next) in [(nil, false, nil), (nil, true, true), (true, false, false),
                                         (false, true, true), (false, false, false)] as [(Bool?, Bool, Bool?)] {
            XCTAssertEqual(HvfRetinaResolutionToggle.saved(current, enabled: enabled), next)
        }

        for (driver, allows3D, offered) in [(nil, nil, false), (true, true, false), (true, false, true)] as [(Bool?, Bool?, Bool)] {
            var other = saved; other.virtioDisplayDriverInstalled = driver; other.experimental3DAllowed = allows3D
            XCTAssertEqual(HvfEngineConfig.libraryVM(other, rootURL: fixture.root)?.offersRetinaResolution, offered)
        }
    }

    /// Host-only, so it changes while Windows runs: at once for the display, and in vm.json once the VM
    /// stops (a running VM keeps the registration it started with). It was locked until a restart.
    func testTheToggleAppliesWhileRunningAndIsSavedAtStop() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        var saved = fixture.config(); saved.virtioDisplayDriverInstalled = true; fixture.save(saved)
        let url = fixture.registration(saved), original = try Data(contentsOf: url)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let toggle = HvfRetinaResolutionToggle(session: session, setting: .constant(nil))
        XCTAssertFalse(toggle.isDisabled)
        session.connectionState = .connected(host: "fixture")
        XCTAssertFalse(toggle.isDisabled)
        XCTAssertTrue(session.applyRetinaResolutionToggle(true) == (true, nil))
        XCTAssertTrue(session.config.requestsRetinaResolution, "applies to the running VM at once")
        XCTAssertEqual(try Data(contentsOf: url), original, "vm.json waits for the stop")
        session.connectionState = .stopped
        session.markStopped()
        XCTAssertEqual(library.latestConfiguration(for: saved).retinaResolution, true)
        XCTAssertNil(HvfHostSettingLiveSave.pending[saved.slug])
    }

    /// On and then off while Windows runs is saved as off (`false`), not as never set: Windows keeps the
    /// scale Retina mode set, so later starts must keep naming 100 %.
    func testOnThenOffWhileRunningIsSavedAsOffAtStop() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        var saved = fixture.config(); saved.virtioDisplayDriverInstalled = true; fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .connected(host: "fixture")
        XCTAssertTrue(session.applyRetinaResolutionToggle(true) == (true, nil))
        XCTAssertTrue(session.applyRetinaResolutionToggle(false) == (false, nil))
        session.connectionState = .stopped
        session.markStopped()
        XCTAssertEqual(library.latestConfiguration(for: saved).retinaResolution, false)
        XCTAssertNil(HvfHostSettingLiveSave.pending[saved.slug])
    }

    func testTurningOffAfterAFailedFirstRetinaSaveStillRequests100Percent() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        var saved = f.config(); saved.virtioDisplayDriverInstalled = true; f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .connected(host: "fixture")
        XCTAssertTrue(session.applyRetinaResolutionToggle(true) == (true, nil))
        session.connectionState = .stopped
        XCTAssertNotNil(HvfHostSettingLiveSave.saveIfStopped(session, publish: { _, _ in
            .notPublished(CocoaError(.fileWriteOutOfSpace))
        }))

        let draft = HvfVMSettingsDraft(session: session)
        draft.name = "Work PC"
        XCTAssertNil(session.applyGuestResolution("1920x1080").message)
        XCTAssertNil(library.latestConfiguration(for: saved).retinaResolution)
        XCTAssertEqual(session.config.retinaResolution, true, "The retained switch is still on")
        let off = session.applyRetinaResolutionToggle(false)
        XCTAssertNil(off.message)
        session.config.retinaResolution = off.setting // the switch writes the returned value through its binding
        XCTAssertTrue(draft.finish())
        let latest = try NativeLibraryReader.readConfig(rootURL: f.root, id: saved.slug)
        XCTAssertEqual(latest.name, "Work PC")
        XCTAssertEqual(latest.guestResolution, "1920x1080")
        XCTAssertEqual(latest.retinaResolution, false)
        XCTAssertEqual(library.selectedDetail?.config.retinaResolution, false)
        XCTAssertEqual(session.config.retinaResizeSetting, false)
        XCTAssertNil(HvfHostSettingLiveSave.pending[saved.slug])
    }

    func testHelpTextIsKoreanAndMarkedExperimental() {
        let text = HvfRetinaResolutionToggle.helpText(persists: true)
        for needle in ["Experimental", "native pixels", "200%", "CPU", "blurry", "standard resolution", "later turn it off", "100%",
                       "overrides custom Windows scaling", "apply at once"] {
            XCTAssertTrue(text.contains(needle), needle)
        }
        XCTAssertFalse(HvfRetinaResolutionToggle.helpText(persists: false).contains("apply at once"))
    }

    /// A desktop in points on a Retina screen is shown at twice its size: each pixel repeated, not
    /// smoothed (the layer's default made Windows' text soft). Any other fit stays smoothed.
    func testAWholeMultipleRepeatsPixelsAndAnyOtherFitSmooths() {
        func filter(_ frame: CGSize, _ view: CGSize, _ scale: CGFloat) -> CALayerContentsFilter {
            FBLayerView.magnificationFilter(frame: frame, view: view, scale: scale)
        }
        let window = CGSize(width: 1280, height: 800)
        XCTAssertEqual(filter(window, window, 2), .nearest)
        XCTAssertEqual(filter(CGSize(width: 640, height: 400), window, 2), .nearest, "4x")
        XCTAssertEqual(filter(CGSize(width: 2560, height: 1600), window, 2), .linear, "1:1, Retina resolution")
        XCTAssertEqual(filter(window, window, 1), .linear, "1:1")
        XCTAssertEqual(filter(CGSize(width: 1024, height: 768), window, 2), .linear, "letterboxed while Windows switches modes")
        XCTAssertEqual(filter(.zero, window, 2), .linear)
    }

    func testAFrameOfTheBackingSizeIsShownOneToOne() {
        func gravity(_ frame: CGSize, _ view: CGSize, _ scale: CGFloat) -> CALayerContentsGravity {
            FBLayerView.contentsGravity(frame: frame, view: view, scale: scale)
        }
        let window = CGSize(width: 1280, height: 800)
        XCTAssertEqual(gravity(CGSize(width: 2560, height: 1600), window, 2), CALayerContentsGravity.center)
        XCTAssertEqual(gravity(CGSize(width: 2001, height: 1400), CGSize(width: 1000.5, height: 700), 2),
                       CALayerContentsGravity.center)
        XCTAssertEqual(gravity(window, window, 1), CALayerContentsGravity.center)
        XCTAssertEqual(gravity(window, window, 2), CALayerContentsGravity.resizeAspect, "a frame in points on a 2x screen")
        XCTAssertEqual(gravity(CGSize(width: 2560, height: 1600), CGSize(width: 1300, height: 800), 2),
                       CALayerContentsGravity.resizeAspect, "the window changed before the guest's mode did")
        XCTAssertEqual(gravity(.zero, .zero, 2), CALayerContentsGravity.resizeAspect)
    }

    func testTheViewPlacesFramesAgainAfterAResize() throws {
        try HvfFramebufferAvailabilityFixture.run { _, _, view, _ in
            // The fixture shows a 1x1 frame in a 100x100 view without a window, so at scale 1.
            XCTAssertEqual(view.layer?.contentsGravity, CALayerContentsGravity.resizeAspect)
            view.setFrameSize(NSSize(width: 1, height: 1))
            XCTAssertEqual(view.layer?.contentsGravity, CALayerContentsGravity.center)
            XCTAssertEqual(view.layer?.contentsScale, 1)
            view.setFrameSize(NSSize(width: 100, height: 100))
            XCTAssertEqual(view.layer?.contentsGravity, CALayerContentsGravity.resizeAspect)
        }
    }

    /// The pointer is normalised to 0...32767 over the shown frame, so a frame in backing pixels maps
    /// exactly as the same window's frame in points.
    func testPointerMappingIsTheSameForAFrameInBackingPixels() {
        let view = CGSize(width: 1280, height: 800), pixels = CGSize(width: 2560, height: 1600)
        for location in [CGPoint(x: 0, y: 0), CGPoint(x: 640, y: 400), CGPoint(x: 1280, y: 800), CGPoint(x: 333.5, y: 701.25)] {
            let expected = HvfDisplayCoordinates.absolutePointer(location: location, viewSize: view, imageSize: view)
            let mapped = HvfDisplayCoordinates.absolutePointer(location: location, viewSize: view, imageSize: pixels)
            XCTAssertNotNil(mapped)
            XCTAssertEqual(mapped?.x, expected?.x)
            XCTAssertEqual(mapped?.y, expected?.y)
        }
        let corner = HvfDisplayCoordinates.absolutePointer(location: CGPoint(x: 1280, y: 800), viewSize: view, imageSize: pixels)
        XCTAssertEqual(corner?.x, 32_767)
        XCTAssertEqual(corner?.y, 32_767)
    }

    /// Pointer mapping and the guest's hardware cursor (its sprite, and the Mac cursor's size) place the
    /// frame with HvfDisplayFit. For a frame of the backing size that is the whole view at 1/scale,
    /// exactly where `.center` at `contentsScale = scale` shows it.
    func testTheDisplayFitOfABackingSizeFrameIsTheWholeView() throws {
        for view in [CGSize(width: 1280, height: 800), CGSize(width: 1728, height: 1117), CGSize(width: 1000.5, height: 700)] {
            let frame = CGSize(width: view.width * 2, height: view.height * 2)
            XCTAssertEqual(FBLayerView.contentsGravity(frame: frame, view: view, scale: 2), CALayerContentsGravity.center)
            let fit = try XCTUnwrap(HvfDisplayFit(viewSize: view, imageSize: frame))
            XCTAssertEqual(fit.rect, CGRect(origin: .zero, size: view), "\(view)")
            XCTAssertEqual(fit.scale, 0.5, "a 64-pixel guest cursor is 32 points")
        }
    }
}
