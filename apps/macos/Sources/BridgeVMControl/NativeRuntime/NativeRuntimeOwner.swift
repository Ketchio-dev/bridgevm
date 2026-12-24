import Foundation

final class NativeRuntimeOwner: @unchecked Sendable {
    let library: NativeRuntimeLibraryHandle
    let endpoint: NativeRuntimeEndpoint
    private let mutex = NSLock()
    private var closed = false
    private var server: NativeRuntimeServer?

    init(library: NativeRuntimeLibraryHandle) throws {
        let endpoint = try NativeRuntimeEndpoint(library: library.identity, create: true)
        try endpoint.lockForOwner()
        do { try endpoint.validate(); try library.validateCurrentIdentity() }
        catch { endpoint.unlockForOwner(); throw error }
        self.library = library; self.endpoint = endpoint
    }
    func start(controlHandler: NativeRuntimeRequestRouter.ControlHandler? = nil,
               startHandler: NativeRuntimeRequestRouter.StartHandler? = nil, installHandler: NativeRuntimeRequestRouter.InstallHandler? = nil,
               settingsHandler: NativeRuntimeRequestRouter.SettingsHandler? = nil,
               handler: @escaping NativeRuntimeServer.Handler) throws {
        mutex.lock(); defer { mutex.unlock() }
        guard !closed, server == nil else { throw NativeRuntimeError.ownerBusy }
        server = try NativeRuntimeServer(library: library, endpoint: endpoint,
            validateOwner: { [weak self] in
                guard let self else { throw NativeRuntimeError.ownerUnavailable }
                try self.validateCurrentOwnership()
            }, router: .init(library: library.identity, status: handler, control: controlHandler, start: startHandler,
                             install: installHandler, settings: settingsHandler))
    }

    /// The lock is held for the whole session, so a request only rechecks that the owner is open and the
    /// library folder is still the one it owns (it may have been moved or replaced).
    func validateCurrentOwnership() throws {
        mutex.lock(); defer { mutex.unlock() }
        guard !closed else { throw NativeRuntimeError.ownerUnavailable }
        try library.validateCurrentIdentity()
    }

    func close() {
        mutex.lock()
        guard !closed else { mutex.unlock(); return }
        closed = true
        let active = server; server = nil
        mutex.unlock()
        active?.close()
        endpoint.unlockForOwner()
    }

    deinit { close() }
}
