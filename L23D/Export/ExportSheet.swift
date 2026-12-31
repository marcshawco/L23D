import SwiftUI

/// Pick a format and options, export, then share the file.
struct ExportSheet: View {
    let scan: Scan

    @Environment(\.dismiss) private var dismiss
    @State private var options = ExportOptions()
    @State private var isExporting = false
    @State private var exportedURL: URL?
    @State private var exportedSize: Int64?
    @State private var errorMessage: String?
    @State private var hasLightMap = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Format", selection: $options.format) {
                        ForEach(ExportOptions.Format.allCases) { format in
                            Text(format.title).tag(format)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(options.format.help)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Format")
                } footer: {
                    if options.format.isPreset {
                        Text("The best settings for \(options.format.title) are already picked. Change them below if you like.")
                    }
                }

                if options.format.isPreset {
                    exportSection
                    Section("After exporting") {
                        ForEach(Array(options.format.steps.enumerated()), id: \.offset) { index, step in
                            Label(step, systemImage: "\(index + 1).circle")
                                .font(.callout)
                        }
                    }
                }

                if options.format != .blender {
                    Section {
                        Toggle("Remove room lighting", isOn: $options.removeLighting)
                            .disabled(!hasLightMap)
                    } header: {
                        Text("Lighting")
                    } footer: {
                        Text(hasLightMap
                             ? "Takes the light and shadows of the room out of the colors, so your game or 3D app can light the model itself. Turn off to keep the colors as scanned."
                             : "Needs a model built with Build HQ on Mac, on a Mac that has Blender. The Blender export does this by itself.")
                    }
                }

                Section("File name") {
                    TextField("Name", text: $options.fileName)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                }

                Section {
                    Picker("Pivot", selection: $options.pivot) {
                        ForEach(ExportOptions.Pivot.allCases) { pivot in
                            Text(pivot.title).tag(pivot)
                        }
                    }
                    Text(options.pivot.help)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Origin point")
                }

                if options.format == .obj {
                    Section {
                        Picker("Units", selection: $options.units) {
                            ForEach(ExportOptions.Units.allCases) { units in
                                Text(units.title).tag(units)
                            }
                        }
                    } header: {
                        Text("Units")
                    } footer: {
                        Text("OBJ files don't store units. Blender, Unity and Godot expect meters; Unreal expects centimeters.")
                    }
                }

                Section {
                    Picker("Detail", selection: $options.detail) {
                        ForEach(ExportOptions.Detail.allCases) { detail in
                            Text(detail.title).tag(detail)
                        }
                    }
                } header: {
                    Text("Triangles")
                } footer: {
                    if let triangles = scan.triangleCount {
                        Text("About \(Int(Double(triangles) * options.detail.ratio).formatted()) triangles. Use Low or Very low for mobile games and background props.")
                    }
                }

                Section {
                    Picker("Max texture size", selection: $options.maxTextureSize) {
                        ForEach(ExportOptions.TextureSize.allCases) { size in
                            Text(size.title).tag(size)
                        }
                    }
                } header: {
                    Text("Textures")
                } footer: {
                    Text(scan.isPhoneCopy == true
                         ? "This is a lighter copy. For full detail, use the model or Blender scene in L23D HQ on your Mac."
                         : "Smaller textures load faster in games and make the file smaller.")
                }

                if !options.format.isPreset { exportSection }
            }
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                options.fileName = ExportService.safeFileName(scan.name)
            }
            .task {
                let model = scan.folder.activeModelFile
                hasLightMap = await Task.detached { LightMap.exists(in: model) }.value
            }
            .onChange(of: options.format) { options.applyPreset() }
            .onChange(of: options) {
                // Options changed: the old file no longer matches.
                exportedURL = nil
                exportedSize = nil
                errorMessage = nil
            }
        }
    }

    /// The button and the finished file. Near the top for presets, which need no other choices.
    private var exportSection: some View {
        Section {
            Button {
                Task { await runExport() }
            } label: {
                HStack {
                    Spacer()
                    if isExporting {
                        ProgressView()
                    } else {
                        Label("Export \(options.format.isPreset ? "for " : "")\(options.format.title)", systemImage: "square.and.arrow.down")
                    }
                    Spacer()
                }
            }
            .disabled(isExporting)

            if let exportedURL {
                ShareLink(item: exportedURL, preview: SharePreview(exportedURL.lastPathComponent)) {
                    HStack {
                        Label(exportedURL.lastPathComponent, systemImage: "square.and.arrow.up")
                        Spacer()
                        if let exportedSize {
                            Text(Format.bytes(exportedSize))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } footer: {
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            } else if exportedURL != nil {
                Text("Tap the file to send it with AirDrop, save it to Files, or open it in another app.")
            }
        }
    }

    private func runExport() async {
        isExporting = true
        errorMessage = nil
        defer { isExporting = false }
        let size = scan.size.map { SIMD3(Float($0.x), Float($0.y), Float($0.z)) }
        do {
            let url = try await ExportService.export(
                modelURL: scan.folder.activeModelFile,
                realSize: size,
                options: options,
                to: scan.folder.exports,
                generator: "L23D \(Bundle.main.versionString)"
            )
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
            exportedSize = (attributes?[.size] as? NSNumber)?.int64Value
            exportedURL = url
        } catch {
            errorMessage = "Export failed: \(error.localizedDescription)"
        }
    }
}
