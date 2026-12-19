import CryptoKit
import Foundation
import SwiftUI

/// Offline-first storage for road cameras and speed-limit signs:
/// 1. Personal camera pins (dropped on the road / via Siri / Shortcuts)
/// 2. Optional imported or manifest-updated pack (`.json`, `.json.gz`, GeoJSON, or CSV)
/// 3. Bundled OpenStreetMap Hanoi fallback (`cameras-hanoi.json`)
@MainActor
final class WarningsStore: ObservableObject {
    static let shared = WarningsStore()

    struct PackMeta: Codable, Equatable, Sendable {
        let revision: String
        let source: String
        let cameraCount: Int
        let signCount: Int
        let sha256: String?
        let updatedAt: Date
    }

    private struct StoredPack: Codable {
        let revision: String
        let source: String
        let cameras: [CameraPin]
        let signs: [RoadSign]
        let vehicleSpeedCapKmh: Int?
        let sha256: String?
        let updatedAt: Date
    }

    private struct RemoteManifest: Decodable {
        let revision: String?
        let url: String
        let sha256: String?
        let sizeBytes: Int?
    }

    private static let manifestURLKey = "warningsManifestURL"
    private static let lastCheckKey = "warningsLastPackCheck"
    private static let updateInterval: TimeInterval = 24 * 60 * 60
    private static let maxManifestBytes = 64 * 1024
    private static let maxBundleBytes = 32 * 1024 * 1024

    @Published private(set) var personalPins: [CameraPin] = []
    @Published private(set) var packMeta: PackMeta?
    @Published var manifestURLString: String = UserDefaults.standard.string(forKey: manifestURLKey) ?? "" {
        didSet {
            let trimmed = manifestURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed, forKey: Self.manifestURLKey)
        }
    }
    @Published private(set) var updatingPack = false
    @Published var statusMessage: String?

    private let bundledCameras: [CameraPin]
    private var installedPack: StoredPack?
    private let folderURL: URL
    private let personalPinsURL: URL
    private let packURL: URL

    var totalCameraCount: Int {
        personalPins.count + (installedPack?.cameras.count ?? 0) + bundledCameras.count
    }

    var totalSignCount: Int {
        installedPack?.signs.count ?? 0
    }

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        folderURL = base.appendingPathComponent("warnings", isDirectory: true)
        personalPinsURL = folderURL.appendingPathComponent("personal-pins.json")
        packURL = folderURL.appendingPathComponent("pack.json")
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

        if let bundledURL = Bundle.main.url(forResource: "cameras-hanoi", withExtension: "json"),
           let data = try? Data(contentsOf: bundledURL),
           let parsed = try? WarningDataset.parse(data: data, defaultSource: "osm") {
            bundledCameras = parsed.cameras
        } else {
            bundledCameras = []
        }

        if let data = try? Data(contentsOf: personalPinsURL),
           let decoded = try? JSONDecoder().decode([CameraPin].self, from: data) {
            personalPins = decoded
        }

        if let data = try? Data(contentsOf: packURL),
           let decoded = try? JSONDecoder().decode(StoredPack.self, from: data) {
            installedPack = decoded
            packMeta = PackMeta(
                revision: decoded.revision,
                source: decoded.source,
                cameraCount: decoded.cameras.count,
                signCount: decoded.signs.count,
                sha256: decoded.sha256,
                updatedAt: decoded.updatedAt
            )
        }
    }

    // MARK: - Route dataset

    /// Combines personal pins, installed pack (if any), and bundled Hanoi OSM fallback,
    /// bbox-filtered around `shape`.
    func dataset(for shape: [Coordinate]) -> WarningDataset {
        var cameras = personalPins
        var signs: [RoadSign] = []
        var cap: Int?
        var rev = ""
        var src = "osm"

        if let pack = installedPack {
            cameras.append(contentsOf: pack.cameras)
            signs = pack.signs
            cap = pack.vehicleSpeedCapKmh
            rev = pack.revision
            src = pack.source
        }
        cameras.append(contentsOf: bundledCameras)

        return WarningDataset(revision: rev, source: src, cameras: cameras, signs: signs,
                              vehicleSpeedCapKmh: cap)
            .filtered(around: shape)
    }

    // MARK: - Personal pins

    @discardableResult
    func addPersonalPin(coordinate: Coordinate, kind: CameraKind = .speed,
                        headingDeg: Double? = nil, speedKmh: Int? = nil) -> CameraPin {
        let validHeading = headingDeg.flatMap { $0.isFinite && (0...360).contains($0) ? $0 : nil }
        let pin = CameraPin(
            id: "personal:\(UUID().uuidString)",
            lat: coordinate.lat,
            lon: coordinate.lon,
            kind: kind,
            dirDeg: validHeading,
            source: "personal",
            speedKmh: speedKmh
        )
        personalPins.insert(pin, at: 0)
        persistPersonalPins()
        return pin
    }

    func removePersonalPins(at offsets: IndexSet) {
        var updated = personalPins
        for index in offsets.sorted(by: >) where updated.indices.contains(index) {
            updated.remove(at: index)
        }
        personalPins = updated
        persistPersonalPins()
    }

    func clearPersonalPins() {
        personalPins = []
        persistPersonalPins()
    }

    private func persistPersonalPins() {
        do {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(personalPins)
            try data.write(to: personalPinsURL, options: .atomic)
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    // MARK: - Pack file import

    func importFile(at url: URL) throws -> (cameras: Int, signs: Int) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        guard data.count <= Self.maxBundleBytes else {
            throw WarningDataset.ParseError(message: String(localized: "Pack file is too large."))
        }
        let dataset = try WarningDataset.parse(data: data, defaultSource: "pack")
        let rev = dataset.revision.isEmpty ? url.lastPathComponent : dataset.revision
        let digest = Self.sha256Hex(data)
        try install(dataset: dataset, revision: rev, sha256: digest)
        return (dataset.cameras.count, dataset.signs.count)
    }

    func removeImportedPack() {
        installedPack = nil
        packMeta = nil
        try? FileManager.default.removeItem(at: packURL)
        statusMessage = nil
    }

    private func install(dataset: WarningDataset, revision: String, sha256: String?) throws {
        let now = Date()
        let stored = StoredPack(
            revision: revision,
            source: dataset.source.isEmpty ? "pack" : dataset.source,
            cameras: dataset.cameras,
            signs: dataset.signs,
            vehicleSpeedCapKmh: dataset.vehicleSpeedCapKmh,
            sha256: sha256,
            updatedAt: now
        )
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let encoded = try JSONEncoder().encode(stored)
        try encoded.write(to: packURL, options: .atomic)
        installedPack = stored
        packMeta = PackMeta(
            revision: stored.revision,
            source: stored.source,
            cameraCount: stored.cameras.count,
            signCount: stored.signs.count,
            sha256: stored.sha256,
            updatedAt: now
        )
    }

    // MARK: - Optional remote manifest updater

    func updatePackIfDue() {
        let raw = manifestURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !updatingPack else { return }
        let lastCheck = UserDefaults.standard.double(forKey: Self.lastCheckKey)
        if lastCheck > 0, Date().timeIntervalSince1970 - lastCheck < Self.updateInterval {
            return
        }
        Task { _ = await updatePack(force: false) }
    }

    @discardableResult
    func updatePack(force: Bool = true) async -> String {
        let raw = manifestURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let manifestURL = URL(string: raw),
              let scheme = manifestURL.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            let msg = String(localized: "Enter a valid manifest URL.")
            if force { statusMessage = msg }
            return msg
        }

        updatingPack = true
        defer { updatingPack = false }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)

        do {
            let manifestData = try await fetchData(from: manifestURL, maxBytes: Self.maxManifestBytes, timeout: 10)
            let manifest = try JSONDecoder().decode(RemoteManifest.self, from: manifestData)

            let remoteRev = manifest.revision?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let remoteSHA = manifest.sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let current = packMeta {
                let sameSHA = remoteSHA != nil && !remoteSHA!.isEmpty && current.sha256?.lowercased() == remoteSHA
                let sameRev = !remoteRev.isEmpty && current.revision == remoteRev && (remoteSHA?.isEmpty ?? true)
                if sameSHA || sameRev {
                    let msg = String(localized: "Pack is up to date.")
                    statusMessage = msg
                    return msg
                }
            }

            guard let bundleURL = URL(string: manifest.url, relativeTo: manifestURL)?.absoluteURL else {
                throw WarningDataset.ParseError(message: String(localized: "Invalid pack URL in manifest."))
            }
            let bundleData = try await fetchData(from: bundleURL, maxBytes: Self.maxBundleBytes, timeout: 30)
            if let expectedSize = manifest.sizeBytes, expectedSize > 0, bundleData.count != expectedSize {
                throw WarningDataset.ParseError(message: String(localized: "Pack size did not match manifest."))
            }
            let actualSHA = Self.sha256Hex(bundleData)
            if let remoteSHA, !remoteSHA.isEmpty, actualSHA != remoteSHA {
                throw WarningDataset.ParseError(message: String(localized: "Pack checksum verification failed."))
            }

            let dataset = try WarningDataset.parse(data: bundleData, defaultSource: "pack")
            let finalRev = remoteRev.isEmpty ? dataset.revision : remoteRev
            try install(dataset: dataset, revision: finalRev, sha256: actualSHA)
            let msg = String(localized: "Updated pack: \(dataset.cameras.count) cameras, \(dataset.signs.count) signs.")
            statusMessage = msg
            return msg
        } catch {
            let msg = error.localizedDescription
            if force { statusMessage = msg }
            return msg
        }
    }

    private func fetchData(from url: URL, maxBytes: Int, timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("PebbleOpenNav/warnings-pack", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw WarningDataset.ParseError(message: String(localized: "Couldn't download warnings pack."))
        }
        guard data.count <= maxBytes else {
            throw WarningDataset.ParseError(message: String(localized: "Pack file is too large."))
        }
        return data
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
