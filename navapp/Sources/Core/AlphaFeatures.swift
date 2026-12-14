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

    /// Metres left in the segment the rider is in at `alongM` (0 when past the end
    /// or no segments). The sustained-speeding gate keys off this: see
    /// `SpeedAlert.longSegmentMinM`.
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

/// Speeding state for one sample, mirroring G Navigation's settings model:
/// a limit can be known without speeding (under it), a warning zone between
/// the limit and limit+margin, and speeding beyond the margin.
public enum SpeedState: Sendable, Equatable {
    case unknown   // no limit known, or no trustworthy speed
    case ok        // at or under the limit
    case overLimit // over the limit but within the alert margin
    case speeding  // over limit + margin: flash + buzz on the watch
}

public enum SpeedAlert {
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
    /// A limit segment at least this long remaining counts as "long distance":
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

/// Enforcement-camera kinds G Navigation alerts on. PebbleOpenNav has no
/// camera data source yet (Valhalla doesn't carry cameras; OSM
/// `highway=speed_camera` nodes would be the open-data source), so this is
/// the alert *policy* only: when to warn, how far ahead.
public enum CameraKind: String, Decodable, Sendable, CaseIterable {
    case speed, redLightSpeed, enforcement, busLane, hov
    case phoneUse, followingDistance, noise, dummy, other
}

public enum CameraAlert {
    /// G Navigation "Auto": warn about 15 seconds of riding ahead, clamped
    /// to 150...500 m.
    public static func alertDistanceM(speedKmh: Double) -> Double {
        min(500, max(150, speedKmh / 3.6 * 15))
    }

    /// Due inside the alert distance; a speeding rider also gets a repeat
    /// warning close to the camera (G Navigation: "spoken again near it if
    /// you are over the limit").
    public static func isDue(distanceM: Double, speedKmh: Double, speeding: Bool) -> Bool {
        guard distanceM >= 0 else { return false }
        if distanceM <= alertDistanceM(speedKmh: speedKmh) { return true }
        return speeding && distanceM <= 150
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
    /// Pins near `route`, in route order. A pin matches when it snaps within
    /// `maxDistanceM` of the route line and — when it carries a direction —
    /// the route's bearing there is within `directionToleranceDeg` of it
    /// (cameras enforce one direction of travel).
    public func alerts(on route: Route, maxDistanceM: Double = 50,
                       directionToleranceDeg: Double = 45) -> [RouteCameraAlert] {
        let shape = route.shape, cum = route.cumulative
        guard shape.count >= 2 else { return [] }
        var out: [RouteCameraAlert] = []
        for pin in self {
            var best: (along: Double, dist: Double, bearing: Double)?
            for i in 0..<(shape.count - 1) {
                let (t, dist) = project(pin.coordinate, onto: shape[i], shape[i + 1])
                if best == nil || dist < best!.dist {
                    best = (cum[i] + t * (cum[i + 1] - cum[i]), dist, shape[i].bearing(to: shape[i + 1]))
                }
            }
            guard let b = best, b.dist <= maxDistanceM else { continue }
            if let dir = pin.dirDeg {
                var diff = abs(b.bearing - dir).truncatingRemainder(dividingBy: 360)
                if diff > 180 { diff = 360 - diff }
                guard diff <= directionToleranceDeg else { continue }
            }
            out.append(RouteCameraAlert(pin: pin, alongM: b.along, distanceFromRouteM: b.dist))
        }
        return out.sorted { $0.alongM < $1.alongM }
    }
}

// MARK: - G Navigation maneuver taxonomy -> Pebble watch icons

/// G Navigation ships 64 maneuver PNGs (turn/fork/merge/ramp/roundabout
/// families, each split by approach angle and side). PebbleOpenNav's watch
/// has 20 icons. Every GNav name maps onto one of the 20 with no new watch
/// icons needed; the only loss is approach-angle fussiness the watch icon
/// already encodes (slight/normal/sharp) and roundabout entry-vs-exit
/// variants collapsing onto the exit direction, which is what the rider
/// actually steers by. See docs/ALPHA-FEATURE-FEASIBILITY.md §3.
public enum GNavManeuverMap {
    public static func watchManeuver(gnavIconName name: String) -> WatchManeuver {
        if name.hasPrefix("destination") { return .arrive }
        if name == "depart" || name == "straight" || name == "name_change" { return .straight }

        if name.hasPrefix("roundabout_") {
            if name.hasSuffix("_straight") { return .roundaboutStraight }
            if name.hasSuffix("_u_turn") { return .roundaboutUturn }
            if name.hasSuffix("_left") { return .roundaboutLeft }
            if name.hasSuffix("_right") { return .roundaboutRight }
            // Enter/exit-only icons: first exit in right-hand traffic, the
            // direction PebbleOpenNav already assumes (Vietnam).
            return name.contains("_ccw") ? .roundaboutLeft : .roundaboutRight
        }

        if name.hasPrefix("on_ramp_") || name.hasPrefix("off_ramp_") {
            if name.hasSuffix("_u_turn_left") { return .uturnLeft }
            if name.hasSuffix("_u_turn_right") { return .uturnRight }
            if name.hasSuffix("_left") { return .rampLeft }
            if name.hasSuffix("_right") { return .rampRight }
            return .straight
        }

        if name.hasPrefix("fork_") {
            return name.hasSuffix("_left") ? .keepLeft : .keepRight
        }
        if name.hasPrefix("merge") {
            if name.hasSuffix("_left") { return .mergeLeft }
            if name.hasSuffix("_right") { return .mergeRight }
            return .straight
        }

        // turn_* and keep_*: angle + side.
        let left = name.hasSuffix("_left")
        if name.contains("u_turn") { return left ? .uturnLeft : .uturnRight }
        if name.contains("sharp") { return left ? .sharpLeft : .sharpRight }
        if name.hasPrefix("keep_") { return left ? .keepLeft : .keepRight }
        if name.contains("slight") { return left ? .slightLeft : .slightRight }
        if left { return .left }
        if name.hasSuffix("_right") { return .right }
        return .straight
    }
}

// MARK: - Speed limits for a route (Valhalla /trace_attributes)

extension OpenMapServices {
    /// Speed-limit segments along `route`, from one /trace_attributes call
    /// snapping the route shape to the map. Best-effort by design: any
    /// failure (offline, server limit, shape too long) throws and the caller
    /// keeps `[]` — no limits shown, navigation unaffected.
    ///
    /// The full 6-digit shape can hold thousands of points; map-snap only
    /// needs the line's course, so sample to ~200 points. Segment distances
    /// come from the matched edges' own lengths, not the samples.
    public static func speedLimits(for route: Route, costing: Costing) async throws -> [SpeedLimitSegment] {
        let shape = route.shape
        guard shape.count >= 2 else { return [] }
        let stride = max(1, shape.count / 200)
        var sampled = stride == 1 ? shape : shape.enumerated().filter { $0.offset % stride == 0 }.map(\.element)
        if sampled.last != shape.last { sampled.append(shape[shape.count - 1]) }

        var request = URLRequest(url: valhallaURL.deletingLastPathComponent().appendingPathComponent("trace_attributes"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 20
        let body: [String: Any] = [
            "shape": sampled.map { ["lat": $0.lat, "lon": $0.lon] },
            "costing": costing.rawValue,
            "shape_match": "map_snap",
            "filters": ["attributes": ["edge.speed_limit", "edge.length"]],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw ServiceError(message: "speed limits unavailable")
        }
        return try SpeedLimitSegment.parse(traceAttributes: data)
    }
}

extension SpeedLimitSegment {
    /// Parses a /trace_attributes response (`units: kilometers`, edge
    /// lengths in km) into cumulative segments in metres.
    struct TraceAttributes: Decodable {
        struct Edge: Decodable {
            let speedLimit: Int?
            let length: Double
        }
        let edges: [Edge]
    }

    public static func parse(traceAttributes data: Data) throws -> [SpeedLimitSegment] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let edges = try decoder.decode(TraceAttributes.self, from: data).edges
        var segments: [SpeedLimitSegment] = []
        var at = 0.0
        for edge in edges where edge.length > 0 {
            let end = at + edge.length * 1000
            segments.append(SpeedLimitSegment(startM: at, endM: end, limitKmh: edge.speedLimit ?? 0))
            at = end
        }
        return segments
    }
}
