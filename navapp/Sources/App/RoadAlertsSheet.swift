import SwiftUI
import UniformTypeIdentifiers

/// Modal sheet for offline enforcement-camera pins, sign packs, and optional
/// manifest updates — kept out of the main sheet so riding setup stays uncluttered.
struct RoadAlertsSheet: View {
    @ObservedObject var nav: NavigationController
    @ObservedObject var store: WarningsStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedKind: CameraKind = .speed
    @State private var showImporter = false
    @State private var importError: String?
    @State private var confirmClearPins = false

    private static let quickKinds: [CameraKind] = [.speed, .redLight, .ai, .other]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(coverageTitle)
                            .font(.headline)
                        Text(coverageSubtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)

                    Picker("Camera Type", selection: $selectedKind) {
                        ForEach(Self.quickKinds, id: \.self) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }

                    Button {
                        markCameraHere()
                    } label: {
                        Label("Mark Camera Here", systemImage: "plus.circle.fill")
                    }
                    .disabled(nav.location == nil)

                    if nav.location == nil {
                        Text("Waiting for a GPS fix before pinning a location.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Coverage")
                }

                if !store.personalPins.isEmpty {
                    Section {
                        ForEach(store.personalPins) { pin in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(pin.kind.label)
                                    .font(.body)
                                Text(pinDetail(pin))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                        .onDelete { offsets in
                            store.removePersonalPins(at: offsets)
                            nav.refreshActiveRouteWarnings()
                        }
                    } header: {
                        HStack {
                            Text("Personal Pins")
                            Spacer()
                            Button("Clear") { confirmClearPins = true }
                                .font(.footnote.weight(.medium))
                                .textCase(nil)
                                .foregroundStyle(.primary.opacity(0.8))
                                .tint(.primary)
                        }
                    }
                }

                Section {
                    Button {
                        showImporter = true
                    } label: {
                        Label("Import Pack File…", systemImage: "square.and.arrow.down")
                    }

                    if let meta = store.packMeta {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(packSummary(meta))
                                .font(.subheadline)
                            Text(meta.revision.isEmpty ? meta.source : meta.revision)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Button("Remove Imported Pack", role: .destructive) {
                            store.removeImportedPack()
                            nav.refreshActiveRouteWarnings()
                        }
                    }
                } header: {
                    Text("Offline Pack")
                } footer: {
                    Text("Supports PebbleOpenNav JSON, g-navigation packs (.json / .json.gz), GeoJSON, and CSV (lat,lon,kind,heading,speed).")
                }

                Section {
                    TextField("https://…/manifest.json", text: $store.manifestURLString)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    Button {
                        Task {
                            _ = await store.updatePack(force: true)
                            nav.refreshActiveRouteWarnings()
                        }
                    } label: {
                        HStack {
                            Text("Check for Updates")
                            Spacer()
                            if store.updatingPack {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(store.updatingPack || store.manifestURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("Pack Update URL (Optional)")
                } footer: {
                    if let status = store.statusMessage, !status.isEmpty {
                        Text(status)
                    } else {
                        Text("Checked silently at most once a day when set. Leave blank to stay fully offline.")
                    }
                }
            }
            .navigationTitle("Cameras & Signs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: allowedTypes,
                allowsMultipleSelection: false
            ) { result in
                handleImport(result)
            }
            .confirmationDialog("Clear Personal Pins?", isPresented: $confirmClearPins, titleVisibility: .visible) {
                Button("Clear All", role: .destructive) {
                    store.clearPersonalPins()
                    nav.refreshActiveRouteWarnings()
                }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Import Failed", isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(importError ?? "")
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var allowedTypes: [UTType] {
        var types: [UTType] = [.json, .gzip, .commaSeparatedText, .plainText]
        if let geojson = UTType(filenameExtension: "geojson") { types.append(geojson) }
        return types
    }

    private var coverageTitle: String {
        let cams = store.totalCameraCount
        let signs = store.totalSignCount
        if signs > 0 {
            return String(localized: "\(cams) cameras · \(signs) signs")
        }
        return String(localized: "\(cams) cameras")
    }

    private var coverageSubtitle: String {
        var parts: [String] = []
        if store.personalPins.count > 0 {
            parts.append(String(localized: "\(store.personalPins.count) personal"))
        }
        if let meta = store.packMeta {
            let label = meta.revision.isEmpty ? meta.source : meta.revision
            parts.append(String(localized: "Pack: \(label)"))
        }
        parts.append(String(localized: "Bundled OSM (Hanoi)"))
        return parts.joined(separator: " · ")
    }

    private func packSummary(_ meta: WarningsStore.PackMeta) -> String {
        if meta.signCount > 0 {
            return String(localized: "\(meta.cameraCount) cameras · \(meta.signCount) signs")
        }
        return String(localized: "\(meta.cameraCount) cameras")
    }

    private func pinDetail(_ pin: CameraPin) -> String {
        let coords = String(format: "%.5f, %.5f", pin.lat, pin.lon)
        if let deg = pin.dirDeg {
            return "\(coords) · \(Int(deg.rounded()))°"
        }
        return coords
    }

    private func markCameraHere() {
        guard let loc = nav.location else { return }
        let heading: Double? = (loc.course >= 0 && loc.courseAccuracy >= 0 && loc.courseAccuracy < 45 && loc.speed >= 1)
            ? loc.course
            : nil
        store.addPersonalPin(
            coordinate: Coordinate(lat: loc.coordinate.latitude, lon: loc.coordinate.longitude),
            kind: selectedKind,
            headingDeg: heading
        )
        nav.refreshActiveRouteWarnings()
        store.statusMessage = String(localized: "Saved camera pin.")
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                let imported = try store.importFile(at: url)
                nav.refreshActiveRouteWarnings()
                if imported.signs > 0 {
                    store.statusMessage = String(localized: "Imported \(imported.cameras) cameras and \(imported.signs) signs.")
                } else {
                    store.statusMessage = String(localized: "Imported \(imported.cameras) cameras.")
                }
            } catch {
                importError = error.localizedDescription
            }
        case .failure(let error):
            importError = error.localizedDescription
        }
    }
}

extension CameraKind {
    var label: String {
        switch self {
        case .speed: String(localized: "Speed")
        case .redLight: String(localized: "Red Light")
        case .redLightSpeed: String(localized: "Red Light & Speed")
        case .ai: String(localized: "AI Camera")
        case .phoneUse: String(localized: "Phone Use")
        case .seatbelt: String(localized: "Seatbelt")
        case .busLane: String(localized: "Bus Lane")
        default: String(localized: "Other")
        }
    }
}
