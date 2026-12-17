import Foundation

// MARK: - Alpha-feature prototypes (branch `alpha-feature`)
//
// G Navigation-style features evaluated for PebbleOpenNav; see
// docs/ALPHA-FEATURE-FEASIBILITY.md for the full mapping. Everything here is
// off unless wired up: `Route.speedLimits` stays empty (feature off) until
// `OpenMapServices.speedLimits(for:costing:)` succeeds, and the watch treats
// a missing `SpeedLimit` key as "unknown", exactly like `ToCorner`.
//
// Verified against the free public Valhalla server (2026-12): /route carries
// no speed limits, but /trace_attributes returns per-edge `speed_limit`
// (km/h) and `length` (km) for a shape, with `shape_match: "map_snap"`.

/// One stretch of the route with one speed limit, as matched by OpenStreetMap.
public struct SpeedLimitSegment: Sendable, Equatable {
    public let startM: Double
    public let endM: Double
    /// km/h; 0 = no limit known on this stretch (OSM `maxspeed` missing).
    public let limitKmh: Int

    public init(startM: Double, endM: Double, limitKmh: Int) {
        self.startM = startM
        self.endM = endM
        self.limitKmh = limitKmh
    }
}

extension Array where Element == SpeedLimitSegment {
    /// The limit `alongM` metres into the route, or 0 when none is known there.
    /// Segments are in route order and cover the route end to end.
    public func speedLimit(atAlongM alongM: Double) -> Int {
        guard !isEmpty else { return 0 }
        // Last segment starting at or before the point.
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if self[mid].startM <= alongM { lo = mid + 1 } else { hi = mid }
        }
        return lo > 0 ? self[lo - 1].limitKmh : 0
    }

    /// Total length of the merged segment the rider is in at `alongM` (0 when past
    /// the end or no segments). The sustained-speeding gate keys off this so a
    /// long zone keeps its confirmation window through its final kilometre.
    public func segmentLengthM(atAlongM alongM: Double) -> Double {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if self[mid].startM <= alongM { lo = mid + 1 } else { hi = mid }
        }
        guard lo > 0 else { return 0 }
        return Swift.max(0, self[lo - 1].endM - self[lo - 1].startM)
    }

    /// Metres left in the segment the rider is in at `alongM` (0 when past the end
    /// or no segments).
    public func segmentRemainingM(atAlongM alongM: Double) -> Double {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if self[mid].startM <= alongM { lo = mid + 1 } else { hi = mid }
        }
        guard lo > 0 else { return 0 }
        return Swift.max(0, self[lo - 1].endM - alongM)
    }
}

/// Speeding state for one sample, mirroring the speed-limit model:
/// a limit can be known without speeding (under it), a warning zone between
/// the limit and limit+margin, and speeding beyond the margin.
public enum SpeedState: Sendable, Equatable {
    case unknown   // no limit known, or no trustworthy speed
    case ok        // at or under the limit
    case overLimit // over the limit but within the alert margin
    case speeding  // over limit + margin: flash + buzz on the watch
}

public enum SpeedAlert {
    /// Default speeding buffer (+5 km/h) so normal GPS Doppler wobble at the
    /// posted limit doesn't nag, matching typical enforcement tolerance.
    public static let defaultMarginKmh = 5

    /// `speedKmh` NaN/negative or `limitKmh` 0 means unknown.
    public static func state(speedKmh: Double, limitKmh: Int, marginKmh: Int = 0) -> SpeedState {
        guard limitKmh > 0, speedKmh >= 0 else { return .unknown }
        if speedKmh > Double(limitKmh + max(0, marginKmh)) { return .speeding }
        return speedKmh > Double(limitKmh) ? .overLimit : .ok
    }

    /// cm/s (the watch protocol's `Speed` unit) to km/h.
    public static func kmh(fromCms cms: Int) -> Double { Double(cms) * 3.6 / 100 }

    /// Sustained-overspeed confirmation on long limit segments (design:
    /// docs/UX-REVIEW.md, guardrail exceptions). The watch flashes the bottom
    /// band only after this many continuous seconds over the limit, so an
    /// overtake or a GPS spike never false-alarms.
    public static let sustainedRequiredSeconds = 10.0
    /// A limit zone at least this long counts as "long distance":
    /// brief overspeed on it is ignored until sustained; short segments flash
    /// immediately (a 10 s delay could outlast them).
    public static let longSegmentMinM = 1000.0
}

/// Accumulates continuous overspeed time and reports when it is sustained
/// enough to flash. Dips at/under the limit of at most `dipToleranceSeconds`
/// (a speedometer flutter, a stale fix) pause the accumulation instead of
/// resetting it; a longer dip resets and re-arms. Sample gaps are capped so
/// a suspended app can't inflate the count.
public struct SustainedSpeedingTracker: Sendable {
    /// Seconds of continuous overspeed required before flashing.
    public var requiredSeconds: Double
    public var dipToleranceSeconds = 2.0
    public private(set) var isFlashing = false
    private var accumulated = 0.0
    private var lastSampleAt: Date?
    private var underSince: Date?

    public init(requiredSeconds: Double = SpeedAlert.sustainedRequiredSeconds) {
        self.requiredSeconds = requiredSeconds
    }

    /// Feed one speed sample; returns true while sustained speeding should be
    /// shown (flash the watch's bottom band).
    public mutating func update(speedKmh: Double, limitKmh: Int, marginKmh: Int = 0, at now: Date) -> Bool {
        let over = SpeedAlert.state(speedKmh: speedKmh, limitKmh: limitKmh, marginKmh: marginKmh) == .speeding
        if requiredSeconds <= 0 {
            isFlashing = over
            accumulated = 0
            underSince = nil
            lastSampleAt = now
            return isFlashing
        }
        guard let last = lastSampleAt else {
            lastSampleAt = now
            accumulated = 0
            isFlashing = false
            return isFlashing
        }
        let dt = min(max(now.timeIntervalSince(last), 0), 5)
        lastSampleAt = now
        if over {
            if let underSince, now.timeIntervalSince(underSince) > dipToleranceSeconds {
                accumulated = 0
            }
            underSince = nil
            accumulated += dt
            isFlashing = accumulated >= requiredSeconds
        } else {
            if underSince == nil { underSince = now }
            if now.timeIntervalSince(underSince ?? now) > dipToleranceSeconds {
                accumulated = 0
                isFlashing = false
            }
        }
        return isFlashing
    }
}

/// Enforcement-camera kinds supported by the camera dataset schema.
public enum CameraKind: String, Decodable, Sendable, CaseIterable {
    case speed, redLightSpeed, enforcement, busLane, hov
    case phoneUse, followingDistance, noise, dummy, other

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self = CameraKind(rawValue: raw) ?? .other
    }
}

public enum CameraAlert {
    /// Warn about 15 seconds of riding ahead, clamped to 150...500 m.
    public static func alertDistanceM(speedKmh: Double) -> Double {
        min(500, max(150, speedKmh / 3.6 * 15))
    }

    /// Due inside the alert distance ahead of the camera.
    public static func isDue(distanceM: Double, speedKmh: Double, speeding: Bool = false) -> Bool {
        let _ = speeding
        guard distanceM >= 0 else { return false }
        return distanceM <= alertDistanceM(speedKmh: speedKmh)
    }
}

// MARK: - Camera dataset (spike: tools/camera-dataset/build_camera_dataset.py)

/// One enforcement camera from a dataset file (`cameras-hanoi.json` schema:
/// id, lat, lon, kind, dir_deg, source). Personal pins/imports use the same shape.
public struct CameraPin: Decodable, Sendable, Equatable {
    public let id: String
    public let lat: Double
    public let lon: Double
    public let kind: CameraKind
    public let dirDeg: Double?
    public let source: String

    public var coordinate: Coordinate { Coordinate(lat: lat, lon: lon) }

    enum CodingKeys: String, CodingKey {
        case id, lat, lon, kind, source
        case dirDeg = "dir_deg"
    }
}

/// A camera matched onto a route: where along it, and how far off the line.
public struct RouteCameraAlert: Sendable, Equatable {
    public let pin: CameraPin
    public let alongM: Double
    public let distanceFromRouteM: Double
}

/// The dataset file format (`tools/camera-dataset/cameras-hanoi.json`).
public struct CameraDataset: Decodable, Sendable {
    public let generated: String
    public let bbox: [Double]
    public let source: String
    public let cameras: [CameraPin]
}

extension Array where Element == CameraPin {
    /// Pins near `route`, in route order. A pin matches when a route segment snaps
    /// within `maxDistanceM` of it AND — when the pin carries a direction — that
    /// segment's bearing is within `directionToleranceDeg` (so opposite carriageways
    /// on a divided road don't mask the rider's own carriageway).
    public func alerts(on route: Route, maxDistanceM: Double = 50,
                       directionToleranceDeg: Double = 45) -> [RouteCameraAlert] {
        let shape = route.shape, cum = route.cumulative
        guard shape.count >= 2 else { return [] }
        var out: [RouteCameraAlert] = []
        for pin in self {
            var best: (along: Double, dist: Double)?
            for i in 0..<(shape.count - 1) {
                let (t, dist) = project(pin.coordinate, onto: shape[i], shape[i + 1])
                guard dist <= maxDistanceM else { continue }
                if let dir = pin.dirDeg {
                    let bearing = shape[i].bearing(to: shape[i + 1])
                    var diff = abs(bearing - dir).truncatingRemainder(dividingBy: 360)
                    if diff > 180 { diff = 360 - diff }
                    guard diff <= directionToleranceDeg else { continue }
                }
                if best == nil || dist < best!.dist {
                    best = (cum[i] + t * (cum[i + 1] - cum[i]), dist)
                }
            }
            if let b = best {
                out.append(RouteCameraAlert(pin: pin, alongM: b.along, distanceFromRouteM: b.dist))
            }
        }
        return out.sorted { $0.alongM < $1.alongM }
    }
}

// MARK: - Speed limits for a route (Valhalla /trace_attributes)

extension OpenMapServices {
    /// Speed-limit segments along `route`, from one /trace_attributes call
    /// matching the route's encoded polyline to the map. Best-effort by design:
    /// any failure (offline, server limit) throws and the caller keeps `[]`.
    ///
    /// Prefers `shape_match: "edge_walk"` with `edge.begin_shape_index` and
    /// `edge.end_shape_index` so distances map directly onto `route.cumulative`
    /// without drift from Valhalla's untrimmed edge lengths; falls back to
    /// sampled `map_snap` if `edge_walk` fails.
    public static func speedLimits(for route: Route, costing: Costing) async throws -> [SpeedLimitSegment] {
        let shape = route.shape
        guard shape.count >= 2 else { return [] }
        let traceURL = valhallaURL.deletingLastPathComponent().appendingPathComponent("trace_attributes")

        func fetchTrace(body: [String: Any]) async throws -> Data {
            var request = URLRequest(url: traceURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 20
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw ServiceError(message: "speed limits unavailable")
            }
            return data
        }

        let walkBody: [String: Any] = [
            "encoded_polyline": Polyline.encode(shape),
            "costing": costing.rawValue,
            "shape_match": "edge_walk",
            "units": "kilometers",
            "filters": ["attributes": ["edge.speed_limit", "edge.length",
                                       "edge.begin_shape_index", "edge.end_shape_index"]],
        ]
        if let data = try? await fetchTrace(body: walkBody) {
            return try SpeedLimitSegment.parse(traceAttributes: data, cumulative: route.cumulative)
        }

        let stride = max(1, shape.count / 200)
        var sampled = stride == 1 ? shape : shape.enumerated().filter { $0.offset % stride == 0 }.map(\.element)
        if sampled.last != shape.last { sampled.append(shape[shape.count - 1]) }
        let snapBody: [String: Any] = [
            "shape": sampled.map { ["lat": $0.lat, "lon": $0.lon] },
            "costing": costing.rawValue,
            "shape_match": "map_snap",
            "units": "kilometers",
            "filters": ["attributes": ["edge.speed_limit", "edge.length"]],
        ]
        let data = try await fetchTrace(body: snapBody)
        return try SpeedLimitSegment.parse(traceAttributes: data)
    }
}

extension SpeedLimitSegment {
    /// Parses a /trace_attributes response (`units: kilometers`, edge lengths in km
    /// or `begin_shape_index`/`end_shape_index` against `cumulative`) into merged
    /// speed-limit zones in metres.
    struct TraceAttributes: Decodable {
        struct Edge: Decodable {
            let speedLimit: Int?
            let length: Double
            let beginShapeIndex: Int?
            let endShapeIndex: Int?
        }
        let edges: [Edge]
    }

    public static func parse(traceAttributes data: Data, cumulative: [Double]? = nil) throws -> [SpeedLimitSegment] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let edges = try decoder.decode(TraceAttributes.self, from: data).edges
        var segments: [SpeedLimitSegment] = []
        var at = 0.0
        for edge in edges where edge.length > 0 {
            // Valhalla uses 255 for "unlimited" on certain road classes; ignore values outside 1...250.
            let limit = (edge.speedLimit.flatMap { (1...250).contains($0) ? $0 : nil }) ?? 0
            let startM: Double
            let endM: Double
            if let cumulative,
               let b = edge.beginShapeIndex, let e = edge.endShapeIndex,
               b >= 0, e > b, e < cumulative.count {
                startM = cumulative[b]
                endM = cumulative[e]
                at = endM
            } else {
                startM = at
                endM = at + edge.length * 1000
                at = endM
            }
            guard endM > startM else { continue }
            if let last = segments.last, last.limitKmh == limit, abs(last.endM - startM) < 1.0 {
                segments[segments.count - 1] = SpeedLimitSegment(startM: last.startM, endM: endM, limitKmh: limit)
            } else {
                segments.append(SpeedLimitSegment(startM: startM, endM: endM, limitKmh: limit))
            }
        }
        return segments
    }
}
