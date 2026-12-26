import Foundation

/// Failure-only summary of the first-run import screen and the lane library, appended when
/// the imported dashboard never appears, so a stuck import can be told from a failed one. Product text never leaves the helper: stage labels and errors map to fixed
/// tokens, an error no rule knows is reported by its UTF-8 length only, and an OSStatus is
/// kept as a number.
enum A9ImportEndState {
    static let stage = "bridgevm.first-run.import.stage", error = "bridgevm.first-run.import.error"
    static let commit = "bridgevm.create.commit", recover = "bridgevm.first-run.import.recover"
    private static let createError = "bridgevm.create.error"
    static let identifiers: Set<String> = [stage, error, commit, recover, createError]

    static func capture(_ ui: T17UIControlling, request: A9ImportRequest, fileManager: FileManager) -> String {
        describe(try? ui.optionalTexts(identifiers),
                 registrations: A9LaneRegistrations.slugs(request: request, fileManager: fileManager), expected: request.vmSlug)
    }

    /// Appends the end state to a missing-element failure; every other error passes unchanged.
    static func attributed(_ endState: () -> String, _ body: () throws -> Void) throws {
        do { try body() } catch let blocker as T17Blocker where blocker.code == "ui-element-missing" {
            throw T17Blocker(code: blocker.code, detail: String("\(blocker.detail); \(endState())".prefix(1_024)))
        }
    }

    static func describe(_ texts: [String: String]?, registrations: [String]?, expected: String) -> String {
        let screen = texts.map {
            // A preflight refusal stays on the create sheet. Only recognize its fixed code.
            let token = $0[createError] == "hvf-import-invalid" ? "validation" : errorToken($0[error])
            return "stage=\(stageToken($0[stage])),error=\(token),commit=\($0[commit] != nil),recover=\($0[recover] != nil)"
        } ?? "screen=unreadable"
        let lane = registrations.map {
            "lane_registrations=\(min($0.count, 99)),expected_registered=\($0.contains(expected))"
        } ?? "lane_registrations=unreadable"
        return "import_state=v1,\(screen),\(lane)"
    }

    static func stageToken(_ label: String?) -> String {
        guard let label else { return "none" }
        return stages[label] ?? "other"
    }

    static func errorToken(_ message: String?) -> String {
        guard let message else { return "none" }
        let status = osStatus(in: message).map { "/status\($0)" } ?? ""
        if let outer = outcomes.first(where: { message.hasPrefix($0.prefix) }) {
            guard outer.token == "bundle-failed" else { return outer.token + status }
            return "bundle-failed/\(causes.first { message.contains($0.text) }?.token ?? "other")\(status)"
        }
        if validation.contains(where: { message.hasPrefix($0) }) { return "validation" }
        return "unclassified/bytes\(min(message.utf8.count, 99_999))"
    }

    private static func osStatus(in message: String) -> String? {
        guard let range = message.range(of: #"OSStatus -?[0-9]{1,10}"#, options: .regularExpression) else { return nil }
        return String(message[range].dropFirst("OSStatus ".count))
    }

    private static let stages = [
        "Checking input files…": "validating", "Copying VM files…": "copying",
        "Saving the VM to your library…": "saving", "Checking your library…": "reading-library",
        "The VM is ready in your library.": "complete",
        // Keep diagnostics for packages built before the import flow moved to English.
        "입력 파일 확인 중…": "validating", "VM 파일 복사 중…": "copying", "등록 정보 저장 중…": "saving",
        "라이브러리 확인 중…": "reading-library", "라이브러리에서 VM을 확인했습니다.": "complete",
    ]
    private static let outcomes: [(prefix: String, token: String)] = [
        ("Couldn’t add the VM to your library.", "registration-not-saved"),
        ("Could not save the VM registration.", "registration-not-saved"),
        ("BridgeVM kept the VM files but could not confirm the save.", "published-unsynced"),
        ("The VM was saved, but it did not appear in the library.", "saved-not-listed"),
        ("The saved VM could not be opened.", "recovery-failed"),
        ("An import is already in progress.", "already-running"), ("The import did not start.", "not-started"),
        ("BridgeVM couldn’t copy the disk.", "bundle-failed"), ("Could not import the Windows files.", "bundle-failed"), ("Shut down the VM that uses this disk", "disk-in-use"),
        ("VM 번들을 만들지 못했습니다:", "bundle-failed"), ("VM 등록 정보를 저장하지 못했습니다:", "registration-not-saved"),
        ("VM 파일과 등록 정보는 보존했지만", "published-unsynced"), ("VM은 저장했지만 라이브러리에서 찾지 못했습니다", "saved-not-listed"),
        ("저장된 VM을 아직 불러올 수 없습니다", "recovery-failed"), ("VM 가져오기가 이미 진행 중입니다", "already-running"),
        ("VM 가져오기를 시작하지 않았습니다", "not-started"),
    ]
    private static let causes: [(text: String, token: String)] = [
        ("The destination VM already has a vTPM key", "destination-key-exists"), ("Another Keychain operation", "keychain-busy"),
        ("Keychain needs your confirmation", "keychain-interaction"), ("Couldn’t read the vTPM state key", "keychain-read"),
        ("Couldn’t save the vTPM state key", "keychain-write"), ("The Keychain key for this vTPM is missing", "missing-key"),
        ("The vTPM recovery package is damaged", "recovery-package"),
        ("대상 VM ID에 이미 vTPM 키가 있습니다", "destination-key-exists"), ("다른 Keychain 작업이 진행 중입니다", "keychain-busy"),
        ("사용자 확인이 필요합니다", "keychain-interaction"), ("Keychain에서 vTPM 상태 키를 읽지 못했습니다", "keychain-read"),
        ("Keychain에 vTPM 상태 키를 저장하지 못했습니다", "keychain-write"), ("기존 vTPM 상태의 Keychain 키가 없습니다", "missing-key"),
        ("vTPM 복구 패키지가 손상되었거나 코드와 일치하지 않습니다", "recovery-package"), ("vTPM 복구 파일을 찾을 수 없습니다", "recovery-file"),
        ("가져오기에 필요한 엔진 도구가 없거나 안전하지 않습니다", "engine-tool"),
    ]
    private static let validation = [
        "Enter a name for the VM.", "Disk image not found at ", "Choose a disk image file instead of the folder at ",
        "The disk image at ", "To import a ", "UEFI variables file not found at ", "The UEFI variables file must be exactly ",
        "Choose the folder that holds the original TPM data.", "Choose the TPM ", "BridgeVM can’t use the recovery file at ",
        "Choose the vTPM ", "The vTPM recovery file is unavailable at ", "Choose at least 2 GB of memory ",
        "That name is already in your library.", "That name would use an existing VM ID.", "Use 1–", "This is a Windows installer ISO",
        "Choose a readable disk file ", "The Windows disk is empty.", "Choose the matching UEFI variables file ",
        "Choose separate files for the Windows disk ",
        "VM 이름을 입력하세요.", "디스크 이미지를 찾을 수 없습니다:", "디스크 경로가 파일이 아닙니다:", "디스크 이미지가 비어 있습니다:",
        "UEFI vars 파일", "vTPM 상태 경로가 디렉터리가 아닙니다:", "vTPM 복구 파일을 찾을 수 없습니다:", "vTPM 복구 파일을 사용하려면",
        "vTPM 복구 패키지를 선택하세요.", "vTPM 복구 코드 파일을 선택하세요.", "RAM은 2048 MiB 이상",
    ]
}
