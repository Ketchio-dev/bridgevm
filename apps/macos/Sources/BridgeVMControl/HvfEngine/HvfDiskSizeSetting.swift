import SwiftUI

/// The VM's disk size: it only grows, and only while the VM is fully stopped (HvfDiskGrow).
struct HvfDiskSizeSetting: View {
    @ObservedObject var session: HvfEngineSession
    let config: HvfEngineConfig
    var freeSpace: @Sendable (URL) -> Int64? = { HvfImportSpace.available($0) }
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var refreshID = 0
    @State private var capacity: Capacity?
    @State private var readFailed = false
    @Environment(\.locale) private var locale
    @State private var editedSize: String?
    @State private var busy = false
    @State private var expansion: (from: UInt64, to: Int)?

    private var plan: HvfDiskGrow.Plan? { HvfDiskGrow.plan(config: config, repoRoot: session.repoRoot) }
    private var stopped: Bool { session.machineSettingsEditable && !session.hasActiveRuntimeWork }

    struct Capacity {
        let currentBytes: UInt64
        let availableBytes: Int64?

        var range: ClosedRange<Int>? {
            guard let availableBytes else { return nil }
            return HvfDiskGrow.sizeRange(currentBytes: currentBytes, availableBytes: UInt64(max(0, availableBytes)))
        }

        func hint(locale: Locale) -> String {
            guard availableBytes != nil else {
                return "Couldn’t check free space on the VM’s drive. Reopen Settings to try again."
            }
            guard let range else {
                return "To expand the disk, free up more than 10 GiB on the drive that holds this VM."
            }
            return "Up to \(range.upperBound.formatted(.number.locale(locale))) GiB. " + HvfDiskGrow.sparseHelp
        }
    }

    private var currentBytes: UInt64? { capacity?.currentBytes }
    private var range: ClosedRange<Int>? { capacity?.range }

    /// Sizes are binary and labelled GiB, as in the create sheet and the dashboard.
    static func sizeText(_ bytes: UInt64) -> String { HvfDiskGrow.gibText(bytes) }

    /// Accept a whole localized GiB amount. Foundation also parses fractions and exponents as integers.
    static func targetSize(_ text: String, in range: ClosedRange<Int>, locale: Locale) -> Int? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = CharacterSet.decimalDigits.union(CharacterSet(charactersIn: locale.groupingSeparator ?? ""))
        // A closure, not `allSatisfy(digits.contains)`: in release builds that form rejected every digit.
        guard !input.isEmpty, input.unicodeScalars.allSatisfy({ digits.contains($0) }) else { return nil }
        guard let size = input.wholeMatch(of: IntegerFormatStyle<Int>.number.locale(locale))?.output,
              range.contains(size) else { return nil }
        return size
    }

    /// An untouched suggestion follows a restored disk’s size. Even an edit equal to the old
    /// suggestion belongs to the user, so keep it while it is still in range.
    static func targetText(_ edit: String?, in range: ClosedRange<Int>, locale: Locale) -> String {
        edit ?? range.lowerBound.formatted(.number.locale(locale))
    }

    private var validSize: Int? {
        guard let range else { return nil }
        guard let editedSize else { return range.lowerBound }
        return Self.targetSize(editedSize, in: range, locale: locale)
    }

    var body: some View {
        if session.persistsLibraryPreferences, plan != nil {
            VStack(alignment: .leading, spacing: 6) {
                // Plain rows, not LabeledContent: a form folds LabeledContent into one accessibility
                // element, which would hide the field, stepper and button from VoiceOver and automation.
                HStack {
                    Text("Virtual disk size")
                    Spacer()
                    Text(currentBytes.map(Self.sizeText) ?? "—").foregroundStyle(.secondary)
                        .accessibilityLabel(currentBytes.map { "Current size, \(Self.sizeText($0))" } ?? "Current size unknown")
                }
                if stopped, let range {
                    HStack(spacing: 8) {
                        Text("New size")
                        Spacer()
                        if busy { ProgressView().controlSize(.small).accessibilityLabel("Expanding the disk") }
                        TextField("New size", text: Binding(
                            get: { Self.targetText(editedSize, in: range, locale: locale) },
                            set: { editedSize = $0 }
                        ))
                            .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 64)
                            .accessibilityLabel("New virtual disk size in GiB")
                        Stepper("New virtual disk size", value: Binding(
                            get: { validSize ?? range.lowerBound },
                            set: { editedSize = $0.formatted(.number.locale(locale)) }
                        ), in: range).labelsHidden()
                            .fixedSize()
                            .accessibilityValue("\((validSize ?? range.lowerBound).formatted(.number.locale(locale))) GiB")
                        Text("GiB")
                        Button("Expand Disk…") { refresh(confirm: true) }
                            .disabled(validSize == nil)
                            .accessibilityIdentifier("bridgevm.runtime.disk-grow")
                    }
                    .disabled(busy)
                }
                HvfGuestText(note).font(.caption).foregroundColor(.secondary)
                    .accessibilityIdentifier("bridgevm.runtime.disk-grow.status")
            }
            .help(HvfDiskGrow.sparseHelp)
            .onAppear { refresh() }
            .onChange(of: stopped) { _, _ in refresh() }
            .onChange(of: controlActiveState) { _, state in
                if state == .key { refresh() }
            }
            .confirmationDialog(expansion.map { "Expand the virtual disk from \(Self.sizeText($0.from)) to \($0.to) GiB?" } ?? "",
                isPresented: Binding(get: { expansion != nil }, set: { if !$0 { expansion = nil } }),
                titleVisibility: .visible, presenting: expansion) { size in
                Button("Expand Disk") { grow(from: size.from, to: size.to) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                HvfGuestText(HvfDiskGrow.sparseHelp)
            }
        }
    }

    /// The session's latest message: a grow's result until the guest's extend report replaces it.
    private var note: String {
        if busy { return "Expanding the disk…" }
        if readFailed { return "Couldn’t read the disk size. Check that the VM’s drive is connected and its disk is available." }
        if stopped, let range, validSize == nil {
            return "Enter a whole number from \(range.lowerBound.formatted(.number.locale(locale))) to \(range.upperBound.formatted(.number.locale(locale))) GiB."
        }
        if let notice = session.diskGrowNotice { return notice }
        if !stopped { return session.isSuspended ? session.resumeFirstNotice : session.settingsWait(HvfDiskGrow.stopFirst) }
        return capacity?.hint(locale: locale) ?? HvfDiskGrow.sparseHelp
    }

    /// Reads the selected disk's size and, for the sizes offered while stopped, the volume's free space.
    private func refresh(confirm: Bool = false) {
        guard !busy, let plan else { return }
        let target = validSize, original = currentBytes, freeSpace = self.freeSpace
        // A slow read from before an external restore must not replace the newer measurement.
        refreshID += 1
        let request = refreshID
        let reported = session.diskGrowNoticeBytes
        Task {
            let measured = await Task.detached { () -> Capacity? in
                guard let current = try? HvfDiskGrow.currentBytes(plan) else { return nil }
                return Capacity(currentBytes: current, availableBytes: freeSpace(plan.disk.deletingLastPathComponent()))
            }.value
            guard request == refreshID, !busy else { return }
            let previousRange = range
            capacity = measured
            readFailed = measured == nil
            guard let current = measured?.currentBytes else {
                expansion = nil
                return
            }
            session.reconcileDiskGrowNotice(measured: current, reported: reported)
            guard range != nil else {
                expansion = nil
                return
            }
            if range != previousRange, validSize == nil { editedSize = nil }
            if confirm, stopped, let target {
                guard current == original, validSize == target else {
                    session.diskGrowNotice = HvfDiskGrow.reviewSize
                    return
                }
                expansion = (current, target)
            }
        }
    }

    private func grow(from bytes: UInt64, to gib: Int) {
        guard !busy, let plan else { return }
        guard currentBytes == bytes, range?.contains(gib) == true else {
            session.diskGrowNotice = HvfDiskGrow.reviewSize
            return
        }
        guard let task = session.growDisk(plan, from: bytes, toGiB: gib) else { return }
        busy = true
        Task {
            await task.value
            busy = false
            refresh()
        }
    }
}
