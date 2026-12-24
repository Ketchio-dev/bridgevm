import Foundation

extension LibraryModel {
    static let unreadableInstallRequest =
        "Couldn’t read this VM’s installation settings. Check its files and storage, then choose Check Again."

    func canShowWindowsInstall(for config: VMConfig) -> Bool {
        windowsInstallSessions.isActive(slug: config.slug)
            || HvfWindowsInstallRequest.load(bundlePath: config.bundlePath) != nil
    }

    func windowsInstallSession(for config: VMConfig,
        repoRoot: URL? = nil) -> HvfWindowsInstallSession {
        let latest = latestConfiguration(for: config)
        let session = windowsInstallSessions.session(for: latest, libraryRoot: rootURL,
            repoRoot: repoRoot ?? installRepoRoot)
        return bindWindowsInstallSession(session, slug: latest.slug)
    }

    func bindWindowsInstallSession(_ session: HvfWindowsInstallSession, slug: String) -> HvfWindowsInstallSession {
        let identity = LibraryRetainedControlIdentity.install(ObjectIdentifier(session))
        session.onStageChange = { [weak self] in
            // A retained control already forwards this session's stage publisher.
            guard let self, !retainedControlRecords.contains(where: { $0.descriptor.identity == identity }) else { return }
            objectWillChange.send()
        }
        bindInstallAdmissions(session, slug: slug)
        return session
    }

    /// Resolve CLI ownership at check time: detail-view adoption may rebind this
    /// session, and operation.start installs its session before checking admission.
    func bindInstallAdmissions(_ session: HvfWindowsInstallSession, slug: String) {
        let admission: @MainActor (Bool, Bool) -> String? = { [weak self, weak session] continuing, report in
            guard let self, let session else {
                return LibraryModel.unavailableMessage
            }
            let candidate = self.windowsInstallSessions.cliOperations.records[slug]
            let operation = candidate?.session === session ? candidate : nil
            let refusal = self.libraryWorkRefusal(slug: slug, excludingInstall: operation,
                excludingWindowsInstall: continuing ? session : nil,
                owns: { owner, current in
                    current.engineKind == .hvfEngine && current.installPending == true
                        && owner.windowsInstallSessions.owns(session, for: current)
                })
            if report, let refusal { self.operationError = refusal }
            return refusal
        }
        session.workAdmission = { admission(false, $0) }
        session.continuationAdmission = { admission(true, false) }
        session.onCompleted = { [weak self, weak session] in
            guard let self, let session else { return }
            windowsInstallSessions.cliOperations.complete(vmID: slug, session: session)
            reload()
        }
    }
}
