import SwiftData
import SwiftUI

/// "Build on Mac": pick a Mac and a detail level, send the photos, get an HQ model back.
struct HQSendSheet: View {
    @Bindable var scan: Scan

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @State private var browser = HQBrowser()
    @State private var transfer = HQTransfer()
    @State private var selectedMac: HQMac?
    @State private var pairingCode = ""
    @State private var isPaired = false
    @State private var detail: HQDetail = .full
    @State private var pending: HQPendingJob?
    @State private var background: BackgroundBuildTask?

    var body: some View {
        NavigationStack {
            Form {
                if transfer.phase == .idle || isFailed {
                    setupSections
                } else {
                    progressSection
                }
            }
            .navigationTitle("Build on Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(transfer.phase.isActive ? "Stop" : "Close") {
                        transfer.cancel()
                        dismiss()
                    }
                }
            }
            .interactiveDismissDisabled(transfer.phase.isActive)
            .onAppear {
                browser.start()
                pending = HQPendingJob.load(for: scan.id)
            }
            .onDisappear {
                browser.stop()
                UIApplication.shared.isIdleTimerDisabled = false
            }
            .onChange(of: transfer.phase) { _, phase in
                UIApplication.shared.isIdleTimerDisabled = phase.isActive
                updateBackground(phase)
                if case .done = phase { Task { await adoptHQModel() } }
            }
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var setupSections: some View {
        if let pending {
            Section {
                Button {
                    Task { await fetchPending(pending) }
                } label: {
                    Label("Get Finished Model", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity)
                }
                .disabled(mac(named: pending.macName) == nil || HQPairing.key(for: pending.macName) == nil)
                Button("Forget It", role: .destructive) {
                    HQPendingJob.save(nil, for: scan.id)
                    self.pending = nil
                }
            } header: {
                Text("Waiting on \(pending.macName)")
            } footer: {
                Text(mac(named: pending.macName) == nil
                    ? "An \(pending.detail.title) build was sent to \(pending.macName), but the model never came back. Open L23D HQ on that Mac to get it."
                    : "An \(pending.detail.title) build was sent to \(pending.macName), but the connection dropped. The Mac kept building, so you can get the model now.")
            }
        }

        Section {
            if browser.macs.isEmpty {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Looking for Macs running L23D HQ…")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(browser.macs) { mac in
                Button {
                    selectedMac = mac
                    pairingCode = ""
                    isPaired = HQPairing.key(for: mac.name) != nil
                } label: {
                    HStack {
                        Label(mac.name, systemImage: "desktopcomputer")
                        Spacer()
                        if selectedMac == mac { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
                .foregroundStyle(.primary)
            }
            if let problem = browser.problem {
                Text(problem).font(.footnote).foregroundStyle(.orange)
            }
        } header: {
            Text("Mac")
        } footer: {
            Text("Open L23D HQ on your Mac. Both devices must be on the same Wi-Fi.")
        }

        if selectedMac != nil, isPaired {
            Section {
                Label("Paired. Photos and models are encrypted.", systemImage: "lock.fill")
                    .foregroundStyle(.secondary)
            }
        } else if selectedMac != nil {
            Section {
                TextField("8-digit code", text: $pairingCode)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
            } header: {
                Text("Pairing code")
            } footer: {
                Text("Shown in the L23D HQ window on your Mac. You only do this once.")
            }
        }

        Section {
            Picker("Detail", selection: $detail) {
                ForEach(HQDetail.allCases) { level in
                    Text(level.title).tag(level)
                }
            }
            .pickerStyle(.segmented)
            Text(detail.help)
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("Detail")
        }

        Section {
            Button {
                Task { await send() }
            } label: {
                Label("Send \(scan.imageCount > 0 ? "\(scan.imageCount) Photos" : "Photos")", systemImage: "paperplane")
                    .frame(maxWidth: .infinity)
            }
            .disabled(selectedMac == nil || (!isPaired && codeDigits.count != HQSecurity.codeLength))
        } footer: {
            if case .failed(let message) = transfer.phase {
                Text(message).foregroundStyle(.red)
            } else {
                Text("Building can take several minutes. You can switch apps, but keeping L23D open is the safest: iOS may pause it.")
            }
        }
    }

    private var progressSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                switch transfer.phase {
                case .connecting:
                    Label("Connecting to \(selectedMac?.name ?? "Mac")…", systemImage: "lock.fill")
                    ProgressView()
                case .uploading(let fraction):
                    Label("Sending photos", systemImage: "arrow.up.circle")
                    ProgressView(value: fraction)
                    Text(fraction.formatted(.percent.precision(.fractionLength(0)))).font(.caption).foregroundStyle(.secondary)
                case .building(let fraction, let stage):
                    Label("Building on the Mac (\(detail.title))", systemImage: "desktopcomputer")
                    ProgressView(value: fraction)
                    Text("\(stage) · \(fraction.formatted(.percent.precision(.fractionLength(0))))").font(.caption).foregroundStyle(.secondary)
                case .downloading(let fraction):
                    Label("Getting the model", systemImage: "arrow.down.circle")
                    ProgressView(value: fraction)
                case .done:
                    Label("HQ model ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    if transfer.isPhoneCopy {
                        Text("This is a lighter copy with 4K textures, so it runs well on your iPhone. The full model is on \(selectedMac?.name ?? "your Mac"), in L23D HQ.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button("Done") { dismiss() }
                        .buttonStyle(.borderedProminent)
                default:
                    EmptyView()
                }
            }
        }
    }

    private func mac(named name: String) -> HQMac? {
        browser.macs.first { $0.name == name }
    }

    /// The typed code without spaces.
    private var codeDigits: String {
        pairingCode.filter { ("0"..."9").contains($0) }
    }

    private var isFailed: Bool {
        if case .failed = transfer.phase { true } else { false }
    }

    // MARK: - Actions

    private func send() async {
        guard let mac = selectedMac else { return }
        guard let key = await pairedKey(for: mac) else { return }
        beginBackground()
        await transfer.run(
            folder: scan.folder, scanName: scan.name, mode: scan.mode, detail: detail,
            endpoint: mac.endpoint, key: key, destination: scan.folder.hqModelFile
        ) { jobID in
            // From here on the Mac keeps building: remember the job, even if the app gets closed.
            HQPendingJob.save(HQPendingJob(jobID: jobID, macName: mac.name, detail: detail), for: scan.id)
        }
        endBackground()
        noteResult(mac: mac)
        switch transfer.phase {
        case .done:
            HQPendingJob.save(nil, for: scan.id)
            pending = nil
        case .failed:
            if transfer.sentJobID != nil { pending = HQPendingJob.load(for: scan.id) }
        default:
            break
        }
    }

    /// The saved key, or a new one from pairing with the typed code.
    private func pairedKey(for mac: HQMac) async -> Data? {
        if isPaired, let key = HQPairing.key(for: mac.name) { return key }
        let key = await transfer.pair(endpoint: mac.pairingEndpoint, code: codeDigits)
        pairingCode = "" // codes work once
        guard let key else { return nil }
        isPaired = HQPairing.save(key, for: mac.name)
        return key
    }

    /// Asks for a code again if the Mac no longer accepts our key.
    private func noteResult(mac: HQMac) {
        if transfer.needsPairing {
            isPaired = false
            selectedMac = mac
        }
    }

    private func fetchPending(_ job: HQPendingJob) async {
        guard let mac = mac(named: job.macName), let key = HQPairing.key(for: job.macName) else { return }
        selectedMac = mac
        isPaired = true
        detail = job.detail
        beginBackground()
        await transfer.fetch(jobID: job.jobID, endpoint: mac.endpoint, key: key, destination: scan.folder.hqModelFile)
        endBackground()
        noteResult(mac: mac)
        switch transfer.phase {
        case .done:
            HQPendingJob.save(nil, for: scan.id)
            pending = nil
        case .failed(let message) where message.contains("doesn't have that build"):
            HQPendingJob.save(nil, for: scan.id)
            pending = nil
        default:
            break
        }
    }

    // MARK: - Background

    /// Asks iOS to keep the transfer going if the user switches apps.
    private func beginBackground() {
        let task = BackgroundBuildTask(title: "Building on your Mac")
        task.begin(scanName: scan.name) { [transfer] in
            transfer.cancel(reason: transfer.sentJobID == nil
                ? "iOS paused L23D before every photo was sent. Send them again and keep L23D open."
                : "iOS paused L23D, but your Mac keeps building. Tap Get Finished Model to pick it up.")
        }
        background = task
    }

    private func updateBackground(_ phase: HQTransfer.Phase) {
        switch phase {
        case .uploading(let fraction): background?.update(fraction: fraction * 0.3, stage: "Sending photos")
        case .building(let fraction, let stage): background?.update(fraction: 0.3 + fraction * 0.6, stage: stage)
        case .downloading(let fraction): background?.update(fraction: 0.9 + fraction * 0.1, stage: "Getting the model")
        default: break
        }
    }

    private func endBackground() {
        if case .done = transfer.phase { background?.end(success: true) } else { background?.end(success: false) }
        background = nil
    }

    /// Switch the scan to the HQ model and refresh its facts and thumbnail.
    private func adoptHQModel() async {
        let folder = scan.folder
        scan.hqDetail = detail
        scan.isPhoneCopy = transfer.isPhoneCopy
        if let stats = try? await ModelInspector.stats(for: folder.hqModelFile) {
            scan.triangleCount = stats.triangleCount
            scan.size = SIMD3(Double(stats.size.x), Double(stats.size.y), Double(stats.size.z))
        }
        await ModelInspector.writeThumbnail(for: folder.hqModelFile, to: folder.thumbnail)
        try? modelContext.save()
    }
}
