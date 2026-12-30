import SwiftUI

/// The findings of a scan check: warnings in orange, tips in blue, or a green all-clear.
struct ScanReportView: View {
    let report: ScanReport

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !report.hasWarnings {
                row("checkmark.circle.fill", .green, "Photos look good", "\(report.photosChecked) photos checked.")
            }
            ForEach(report.issues) { issue in
                row(issue.isWarning ? "exclamationmark.triangle.fill" : "lightbulb.fill",
                    issue.isWarning ? .orange : .blue, issue.title, issue.advice)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ icon: String, _ color: Color, _ title: String, _ text: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                Text(text).font(.footnote).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: icon).foregroundStyle(color).frame(width: 24)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Shown when the user taps Finish. Checks the scan while it can still be fixed.
/// With no warnings it finishes by itself.
struct ScanReviewSheet: View {
    let check: () async -> ScanReport
    let onKeepScanning: () -> Void
    let onFinish: () -> Void

    @State private var report: ScanReport?

    var body: some View {
        NavigationStack {
            Group {
                if let report, report.hasWarnings {
                    ScrollView {
                        ScanReportView(report: report).padding()
                    }
                    .safeAreaInset(edge: .bottom) {
                        VStack(spacing: 10) {
                            Button(action: onKeepScanning) {
                                Text("Keep Scanning").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            Button(action: onFinish) {
                                Text("Finish Anyway").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                        .controlSize(.large)
                        .padding()
                    }
                    .navigationTitle("Before you finish")
                } else {
                    ProgressView("Checking photos…")
                }
            }
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled()
        .task {
            let result = await check()
            guard !Task.isCancelled else { return }
            report = result
            if !result.hasWarnings { onFinish() }
        }
    }
}
