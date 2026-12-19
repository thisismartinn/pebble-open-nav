import Foundation

/// Vehicle applicability for road-sign speed limits (matching g-navigation `VehicleScope`).
public enum VehicleScope: String, Codable, Sendable, Equatable {
    case all = "ALL"
    case car = "CAR"
    case motorcycle = "MOTORCYCLE"
    case unknown = "UNKNOWN"

    public static func fromWire(_ raw: String?) -> VehicleScope {
        guard let raw else { return .all }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "ALL", "": return .all
        case "CAR", "AUTO": return .car
        case "MOTORCYCLE", "MOTORBIKE", "MOTOR_SCOOTER", "SCOOTER": return .motorcycle
        default: return .unknown
        }
    }

    public func applies(to costing: OpenMapServices.Costing) -> Bool {
        switch self {
        case .all, .unknown: return true
        case .motorcycle: return costing == .motorbike
        case .car: return costing == .car
        }
    }
}

/// Sign types supported by g-navigation `WarningDataset` v1 packs.
public enum RoadSignKind: String, Codable, Sendable, Equatable {
    case speedLimit = "SPEED_LIMIT"
    case speedLimitEnd = "SPEED_LIMIT_END"
    case camera = "CAMERA"
    case roadSign = "ROAD_SIGN"

    public static func fromWire(_ raw: String?) -> RoadSignKind? {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "SPEED_LIMIT": return .speedLimit
        case "SPEED_LIMIT_END": return .speedLimitEnd
        case "CAMERA": return .camera
        case "ROAD_SIGN": return .roadSign
        default: return nil
        }
    }
}

/// A geographic road sign (speed limit, end of limit, or camera sign) from an offline pack.
public struct RoadSign: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let lat: Double
    public let lon: Double
    public let kind: RoadSignKind
    public let valueKmh: Int?
    public let cameraKind: CameraKind?
    public let vehicle: VehicleScope
    public let dirDeg: Double?

    public var coordinate: Coordinate { Coordinate(lat: lat, lon: lon) }

    public init(id: String, lat: Double, lon: Double, kind: RoadSignKind,
                valueKmh: Int? = nil, cameraKind: CameraKind? = nil,
                vehicle: VehicleScope = .all, dirDeg: Double? = nil) {
        self.id = id
        self.lat = lat
        self.lon = lon
        self.kind = kind
        self.valueKmh = valueKmh
        self.cameraKind = cameraKind
        self.vehicle = vehicle
        self.dirDeg = dirDeg
    }
}

/// Unified road-warnings dataset accepting PebbleOpenNav `cameras-hanoi.json`,
/// g-navigation `WarningDataset` v1 (JSON or `.json.gz`), GeoJSON, and CSV.
public struct WarningDataset: Sendable, Equatable {
    public let revision: String
    public let source: String
    public let cameras: [CameraPin]
    public let signs: [RoadSign]
    public let vehicleSpeedCapKmh: Int?

    public static let empty = WarningDataset(revision: "", source: "", cameras: [], signs: [], vehicleSpeedCapKmh: nil)

    public init(revision: String, source: String, cameras: [CameraPin], signs: [RoadSign],
                vehicleSpeedCapKmh: Int? = nil) {
        self.revision = revision
        self.source = source
        self.cameras = cameras
        self.signs = signs
        self.vehicleSpeedCapKmh = vehicleSpeedCapKmh
    }

    /// Errors returned when an imported file or pack cannot be decoded.
    public struct ParseError: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// Fast bounding-box pre-filter around a route polyline.
    public func filtered(around shape: [Coordinate], marginDeg: Double = 0.005) -> WarningDataset {
        guard let first = shape.first else { return self }
        var minLat = first.lat, maxLat = first.lat
        var minLon = first.lon, maxLon = first.lon
        for c in shape.dropFirst() {
            if c.lat < minLat { minLat = c.lat }
            if c.lat > maxLat { maxLat = c.lat }
            if c.lon < minLon { minLon = c.lon }
            if c.lon > maxLon { maxLon = c.lon }
        }
        minLat -= marginDeg; maxLat += marginDeg
        minLon -= marginDeg; maxLon += marginDeg
        let cams = cameras.filter { $0.lat >= minLat && $0.lat <= maxLat && $0.lon >= minLon && $0.lon <= maxLon }
        let sgn = signs.filter { $0.lat >= minLat && $0.lat <= maxLat && $0.lon >= minLon && $0.lon <= maxLon }
        return WarningDataset(revision: revision, source: source, cameras: cams, signs: sgn,
                              vehicleSpeedCapKmh: vehicleSpeedCapKmh)
    }

    /// Decompresses an RFC 1952 gzip payload (`.json.gz`) using Foundation's zlib codec;
    /// returns plain data unchanged.
    public static func decompressIfGzipped(_ data: Data) throws -> Data {
        let raw = Data(data)
        guard raw.count >= 18, raw[0] == 0x1f, raw[1] == 0x8b, raw[2] == 0x08 else {
            return raw
        }
        let flg = raw[3]
        var pos = 10
        if (flg & 0x04) != 0 { // FEXTRA
            guard pos + 2 <= raw.count - 8 else { throw ParseError(message: "Truncated gzip header.") }
            let xlen = Int(raw[pos]) | (Int(raw[pos + 1]) << 8)
            pos += 2 + xlen
        }
        if (flg & 0x08) != 0 { // FNAME
            while pos < raw.count - 8, raw[pos] != 0 { pos += 1 }
            pos += 1
        }
        if (flg & 0x10) != 0 { // FCOMMENT
            while pos < raw.count - 8, raw[pos] != 0 { pos += 1 }
            pos += 1
        }
        if (flg & 0x02) != 0 { // FHCRC
            pos += 2
        }
        guard pos < raw.count - 8 else { throw ParseError(message: "Invalid gzip payload.") }
        let deflatePayload = raw.subdata(in: pos..<(raw.count - 8))
        return try (deflatePayload as NSData).decompressed(using: .zlib) as Data
    }

    /// Parses a dataset from JSON (WarningDataset v1 / cameras-hanoi.json / plain camera array),
    /// gzipped JSON (`.json.gz`), GeoJSON `FeatureCollection`, or CSV (`lat,lon[,kind[,dir_deg[,speed_kmh]]]`).
    /// Malformed individual rows are skipped, matching g-navigation's `WarningJsonParser`.
    public static func parse(data: Data, defaultSource: String = "imported") throws -> WarningDataset {
        let unpacked = try decompressIfGzipped(data)
        guard !unpacked.isEmpty else {
            throw ParseError(message: "Empty file.")
        }

        if let jsonObj = try? JSONSerialization.jsonObject(with: unpacked) {
            if let dict = jsonObj as? [String: Any] {
                if (dict["type"] as? String)?.lowercased() == "featurecollection",
                   let features = dict["features"] as? [[String: Any]] {
                    let cams = parseGeoJSONFeatures(features, defaultSource: defaultSource)
                    guard !cams.isEmpty else { throw ParseError(message: "No valid camera points found.") }
                    return WarningDataset(revision: stringValue(dict, keys: ["revision", "generated"]) ?? "",
                                          source: stringValue(dict, keys: ["source"]) ?? defaultSource,
                                          cameras: cams, signs: [], vehicleSpeedCapKmh: nil)
                }
                let revision = stringValue(dict, keys: ["revision", "generated"]) ?? ""
                let source = stringValue(dict, keys: ["source"]) ?? defaultSource
                let cap = intValue(dict, keys: ["vehicleSpeedCapKmh", "vehicle_speed_cap_kmh"])
                let cameras = parseCameraArray(dict["cameras"] as? [[String: Any]] ?? [], defaultSource: source)
                let signs = parseSignArray(dict["signs"] as? [[String: Any]] ?? [])
                guard !cameras.isEmpty || !signs.isEmpty else {
                    throw ParseError(message: "No valid cameras or signs found.")
                }
                return WarningDataset(revision: revision, source: source, cameras: cameras, signs: signs,
                                      vehicleSpeedCapKmh: cap)
            }
            if let array = jsonObj as? [[String: Any]] {
                let cameras = parseCameraArray(array, defaultSource: defaultSource)
                guard !cameras.isEmpty else { throw ParseError(message: "No valid camera points found.") }
                return WarningDataset(revision: "", source: defaultSource, cameras: cameras, signs: [])
            }
        }

        if let text = String(data: unpacked, encoding: .utf8) {
            let cameras = parseCSV(text, defaultSource: defaultSource)
            guard !cameras.isEmpty else {
                throw ParseError(message: "Couldn't read cameras or signs from this file.")
            }
            return WarningDataset(revision: "", source: defaultSource, cameras: cameras, signs: [])
        }

        throw ParseError(message: "Unsupported file format.")
    }

    // MARK: - Flexible field parsers

    private static func parseCameraArray(_ rows: [[String: Any]], defaultSource: String) -> [CameraPin] {
        var out: [CameraPin] = []
        out.reserveCapacity(rows.count)
        for (idx, row) in rows.enumerated() {
            guard let lat = doubleValue(row, keys: ["lat", "latitude"]),
                  let lon = doubleValue(row, keys: ["lon", "lng", "longitude"]),
                  isValidCoordinate(lat: lat, lon: lon) else { continue }
            let rawKind = stringValue(row, keys: ["kind", "camera_kind", "type"]) ?? "other"
            let id = stringValue(row, keys: ["id", "camera_id"]) ?? "camera-\(idx)"
            let dir = doubleValue(row, keys: ["dir_deg", "headingDegrees", "heading_degrees", "heading_deg", "heading"])
                .flatMap { (0...360).contains($0) ? $0 : nil }
            let speed = intValue(row, keys: ["speedKmh", "speed_kmh", "kmh"])
                .flatMap { (1...300).contains($0) ? $0 : nil }
            let source = stringValue(row, keys: ["source", "origin"]) ?? defaultSource
            out.append(CameraPin(id: id, lat: lat, lon: lon, kind: CameraKind.fromWire(rawKind),
                                 dirDeg: dir, source: source, speedKmh: speed))
        }
        return out
    }

    private static func parseSignArray(_ rows: [[String: Any]]) -> [RoadSign] {
        var out: [RoadSign] = []
        out.reserveCapacity(rows.count)
        for (idx, row) in rows.enumerated() {
            guard let kind = RoadSignKind.fromWire(stringValue(row, keys: ["kind", "sign_kind", "type"])),
                  let lat = doubleValue(row, keys: ["lat", "latitude"]),
                  let lon = doubleValue(row, keys: ["lon", "lng", "longitude"]),
                  isValidCoordinate(lat: lat, lon: lon) else { continue }
            let id = stringValue(row, keys: ["id", "sign_id"]) ?? "sign-\(idx)"
            let valueKmh = intValue(row, keys: ["valueKmh", "value_kmh"])
            let camKind = stringValue(row, keys: ["cameraKind", "camera_kind"]).map(CameraKind.fromWire)
            let vehicle = VehicleScope.fromWire(stringValue(row, keys: ["vehicle", "vehicle_scope"]))
            let dir = doubleValue(row, keys: ["headingDegrees", "heading_degrees", "heading_deg", "dir_deg", "heading"])
                .flatMap { (0...360).contains($0) ? $0 : nil }
            out.append(RoadSign(id: id, lat: lat, lon: lon, kind: kind, valueKmh: valueKmh,
                                cameraKind: camKind, vehicle: vehicle, dirDeg: dir))
        }
        return out
    }

    private static func parseGeoJSONFeatures(_ features: [[String: Any]], defaultSource: String) -> [CameraPin] {
        var out: [CameraPin] = []
        for (idx, f) in features.enumerated() {
            guard let geom = f["geometry"] as? [String: Any],
                  (geom["type"] as? String)?.lowercased() == "point",
                  let coords = geom["coordinates"] as? [Any], coords.count >= 2,
                  let lon = numberDouble(coords[0]), let lat = numberDouble(coords[1]),
                  isValidCoordinate(lat: lat, lon: lon) else { continue }
            let props = f["properties"] as? [String: Any] ?? [:]
            let rawKind = stringValue(props, keys: ["kind", "camera_kind", "type", "enforcement"]) ?? "speed"
            let id = stringValue(props, keys: ["id", "camera_id"])
                ?? (f["id"] as? String)
                ?? "geojson-\(idx)"
            let dir = doubleValue(props, keys: ["dir_deg", "headingDegrees", "heading_degrees", "heading_deg", "heading", "direction"])
                .flatMap { (0...360).contains($0) ? $0 : nil }
            let speed = intValue(props, keys: ["speedKmh", "speed_kmh", "kmh", "maxspeed"])
                .flatMap { (1...300).contains($0) ? $0 : nil }
            let source = stringValue(props, keys: ["source", "origin"]) ?? defaultSource
            out.append(CameraPin(id: id, lat: lat, lon: lon, kind: CameraKind.fromWire(rawKind),
                                 dirDeg: dir, source: source, speedKmh: speed))
        }
        return out
    }

    private static func parseCSV(_ text: String, defaultSource: String) -> [CameraPin] {
        var out: [CameraPin] = []
        for (idx, rawLine) in text.components(separatedBy: .newlines).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 2,
                  let lat = Double(parts[0]), let lon = Double(parts[1]),
                  isValidCoordinate(lat: lat, lon: lon) else { continue }
            let kind = (parts.count >= 3 && !parts[2].isEmpty) ? CameraKind.fromWire(parts[2]) : .speed
            let dir = (parts.count >= 4 ? Double(parts[3]) : nil).flatMap { $0.isFinite && (0...360).contains($0) ? $0 : nil }
            let speed = (parts.count >= 5 ? Int(parts[4]) : nil).flatMap { (1...300).contains($0) ? $0 : nil }
            out.append(CameraPin(id: "csv-\(idx)", lat: lat, lon: lon, kind: kind,
                                 dirDeg: dir, source: defaultSource, speedKmh: speed))
        }
        return out
    }

    private static func isValidCoordinate(lat: Double, lon: Double) -> Bool {
        lat.isFinite && lon.isFinite && (-90...90).contains(lat) && (-180...180).contains(lon)
    }

    private static func stringValue(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let s = dict[key] as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return nil
    }

    private static func numberDouble(_ raw: Any?) -> Double? {
        if let d = raw as? Double, d.isFinite { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber, n.doubleValue.isFinite { return n.doubleValue }
        if let s = raw as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)), d.isFinite { return d }
        return nil
    }

    private static func doubleValue(_ dict: [String: Any], keys: [String]) -> Double? {
        for key in keys {
            guard let raw = dict[key], !(raw is NSNull) else { continue }
            if let d = numberDouble(raw) { return d }
        }
        return nil
    }

    private static func intValue(_ dict: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            guard let raw = dict[key], !(raw is NSNull) else { continue }
            if let i = raw as? Int { return i }
            if let d = raw as? Double, d.isFinite { return Int(d.rounded()) }
            if let n = raw as? NSNumber, n.doubleValue.isFinite { return Int(n.doubleValue.rounded()) }
            if let s = raw as? String {
                let trimmed = s.trimmingCharacters(in: .whitespaces)
                if let i = Int(trimmed) { return i }
                if let d = Double(trimmed), d.isFinite { return Int(d.rounded()) }
            }
        }
        return nil
    }
}

/// Output of resolving a `WarningDataset` onto one route.
public struct ResolvedRouteWarnings: Sendable, Equatable {
    public let cameras: [RouteCameraAlert]
    public let supplementalLimits: [SpeedLimitSegment]
    public let vehicleSpeedCapKmh: Int?

    public init(cameras: [RouteCameraAlert], supplementalLimits: [SpeedLimitSegment],
                vehicleSpeedCapKmh: Int?) {
        self.cameras = cameras
        self.supplementalLimits = supplementalLimits
        self.vehicleSpeedCapKmh = vehicleSpeedCapKmh
    }
}

/// Projects road signs and cameras onto a route, deduplicates overlapping cameras
/// across sources, derives supplemental speed-limit spans from signs, and applies
/// Vietnam's motorbike speed cap (matching g-navigation `WarningResolver`).
public enum WarningResolver {
    public static let signMaxLateralM = 25.0
    public static let signMaxHeadingDeg = 45.0
    public static let cameraMaxLateralM = 30.0
    public static let cameraMaxHeadingDeg = 60.0
    public static let cameraDedupeDistM = 60.0
    public static let cameraDedupeHeadingDeg = 30.0
    public static let supplementalMaxSpanM = 10_000.0

    public static func resolve(dataset: WarningDataset, on route: Route,
                               costing: OpenMapServices.Costing) -> ResolvedRouteWarnings {
        let projectedSigns = projectSigns(dataset.signs, on: route, costing: costing)
        let supplemental = deriveSupplementalLimits(from: projectedSigns, routeLengthM: route.totalLength)

        var allCameras = dataset.cameras
        for item in projectedSigns where item.sign.kind == .camera {
            guard let camKind = item.sign.cameraKind else { continue }
            allCameras.append(CameraPin(
                id: "sign:\(item.sign.id)",
                lat: item.sign.lat,
                lon: item.sign.lon,
                kind: camKind,
                dirDeg: item.sign.dirDeg,
                source: "sign",
                speedKmh: item.sign.valueKmh
            ))
        }

        let matched = allCameras.alerts(on: route, maxDistanceM: cameraMaxLateralM,
                                        directionToleranceDeg: cameraMaxHeadingDeg)
        let deduped = deduplicate(matched)
        return ResolvedRouteWarnings(cameras: deduped, supplementalLimits: supplemental,
                                     vehicleSpeedCapKmh: dataset.vehicleSpeedCapKmh)
    }

    private struct ProjectedSign {
        let sign: RoadSign
        let alongM: Double
    }

    private static func projectSigns(_ signs: [RoadSign], on route: Route,
                                     costing: OpenMapServices.Costing) -> [ProjectedSign] {
        let shape = route.shape, cum = route.cumulative
        guard shape.count >= 2 else { return [] }
        var seenIDs = Set<String>()
        var out: [ProjectedSign] = []
        for sign in signs {
            guard seenIDs.insert(sign.id).inserted,
                  sign.vehicle.applies(to: costing) else { continue }
            if sign.kind == .speedLimit {
                guard let v = sign.valueKmh, (5...150).contains(v) else { continue }
            }
            if sign.kind == .camera && sign.cameraKind == nil { continue }

            var best: (along: Double, dist: Double)?
            for i in 0..<(shape.count - 1) {
                let (t, dist) = project(sign.coordinate, onto: shape[i], shape[i + 1])
                guard dist <= signMaxLateralM else { continue }
                if let dir = sign.dirDeg, bearingDiff(shape[i].bearing(to: shape[i + 1]), dir) > signMaxHeadingDeg {
                    continue
                }
                if best == nil || dist < best!.dist {
                    best = (cum[i] + t * (cum[i + 1] - cum[i]), dist)
                }
            }
            if let b = best {
                out.append(ProjectedSign(sign: sign, alongM: b.along))
            }
        }
        return out.sorted { ($0.alongM, $0.sign.id) < ($1.alongM, $1.sign.id) }
    }

    private static func deriveSupplementalLimits(from signs: [ProjectedSign],
                                                 routeLengthM: Double) -> [SpeedLimitSegment] {
        let limitSigns = signs.filter { $0.sign.kind == .speedLimit || $0.sign.kind == .speedLimitEnd }
        var spans: [SpeedLimitSegment] = []
        for (i, entry) in limitSigns.enumerated() {
            guard entry.sign.kind == .speedLimit, let kmh = entry.sign.valueKmh else { continue }
            let start = entry.alongM
            var end = min(start + supplementalMaxSpanM, max(routeLengthM, start))
            if i + 1 < limitSigns.count {
                end = min(end, limitSigns[i + 1].alongM)
            }
            if end > start {
                spans.append(SpeedLimitSegment(startM: start, endM: end, limitKmh: kmh))
            }
        }
        return mergeAdjacent(spans)
    }

    private static func deduplicate(_ matched: [RouteCameraAlert]) -> [RouteCameraAlert] {
        var accepted: [RouteCameraAlert] = []
        for candidate in matched {
            if let idx = accepted.firstIndex(where: { isDuplicate($0, candidate) }) {
                if priority(of: candidate) > priority(of: accepted[idx]) {
                    accepted[idx] = candidate
                }
            } else {
                accepted.append(candidate)
            }
        }
        return accepted.sorted { $0.alongM < $1.alongM }
    }

    /// Higher tuple wins when merging duplicate cameras across sources.
    private static func priority(of alert: RouteCameraAlert) -> (Int, Int, Double) {
        let sourceRank = alert.pin.source == "personal" ? 2 : (alert.pin.source == "sign" ? 0 : 1)
        let speedRank = alert.pin.speedKmh != nil ? 1 : 0
        return (sourceRank, speedRank, -alert.distanceFromRouteM)
    }

    private static func isDuplicate(_ a: RouteCameraAlert, _ b: RouteCameraAlert) -> Bool {
        guard a.pin.kind == b.pin.kind else { return false }
        guard abs(a.alongM - b.alongM) <= cameraDedupeDistM else { return false }
        guard a.pin.coordinate.distance(to: b.pin.coordinate) <= cameraDedupeDistM else { return false }
        if let da = a.pin.dirDeg, let db = b.pin.dirDeg,
           bearingDiff(da, db) > cameraDedupeHeadingDeg {
            return false
        }
        return true
    }

    private static func bearingDiff(_ a: Double, _ b: Double) -> Double {
        var diff = abs(a - b).truncatingRemainder(dividingBy: 360)
        if diff > 180 { diff = 360 - diff }
        return diff
    }

    /// Splices supplemental sign spans over base Valhalla/OSM spans (supplemental wins on overlap).
    public static func overlaySpeedLimits(base: [SpeedLimitSegment],
                                          supplemental: [SpeedLimitSegment]) -> [SpeedLimitSegment] {
        var result = base
        for add in supplemental where add.endM > add.startM {
            var next: [SpeedLimitSegment] = []
            for existing in result {
                if existing.endM <= add.startM || existing.startM >= add.endM {
                    next.append(existing)
                    continue
                }
                if existing.startM < add.startM {
                    next.append(SpeedLimitSegment(startM: existing.startM, endM: add.startM, limitKmh: existing.limitKmh))
                }
                if existing.endM > add.endM {
                    next.append(SpeedLimitSegment(startM: add.endM, endM: existing.endM, limitKmh: existing.limitKmh))
                }
            }
            next.append(add)
            result = next
        }
        return mergeAdjacent(result.sorted { $0.startM < $1.startM })
    }

    /// Applies Vietnam's motorbike speed cap (matching g-navigation `dt6.o`):
    /// at cap 70 km/h, 80 -> 60 and 90 -> 70; otherwise `min(limit, cap)`.
    public static func applyVehicleCap(_ limitKmh: Int, costing: OpenMapServices.Costing,
                                       explicitCapKmh: Int? = nil) -> Int {
        guard limitKmh > 0 else { return 0 }
        let cap: Int?
        switch costing {
        case .motorbike: cap = explicitCapKmh ?? 70
        case .car: cap = explicitCapKmh
        case .bicycle, .walk: return limitKmh
        }
        guard let cap else { return limitKmh }
        if cap == 70 {
            if limitKmh == 80 { return 60 }
            if limitKmh == 90 { return 70 }
        }
        return min(limitKmh, cap)
    }

    /// Overlays supplemental sign spans onto base limits, applies vehicle caps, and merges adjacent zones.
    public static func effectiveSpeedLimits(base: [SpeedLimitSegment],
                                            supplemental: [SpeedLimitSegment],
                                            costing: OpenMapServices.Costing,
                                            explicitCapKmh: Int? = nil) -> [SpeedLimitSegment] {
        let overlaid = overlaySpeedLimits(base: base, supplemental: supplemental)
        let capped = overlaid.map {
            SpeedLimitSegment(startM: $0.startM, endM: $0.endM,
                              limitKmh: applyVehicleCap($0.limitKmh, costing: costing, explicitCapKmh: explicitCapKmh))
        }
        return mergeAdjacent(capped)
    }

    private static func mergeAdjacent(_ segments: [SpeedLimitSegment]) -> [SpeedLimitSegment] {
        var out: [SpeedLimitSegment] = []
        for seg in segments where seg.endM > seg.startM {
            if let last = out.last, last.limitKmh == seg.limitKmh, abs(last.endM - seg.startM) < 1.0 {
                out[out.count - 1] = SpeedLimitSegment(startM: last.startM, endM: seg.endM, limitKmh: seg.limitKmh)
            } else {
                out.append(seg)
            }
        }
        return out
    }
}
