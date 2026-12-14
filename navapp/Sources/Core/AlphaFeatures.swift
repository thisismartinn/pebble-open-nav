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
}

/// Enforcement-camera kinds G Navigation alerts on. PebbleOpenNav has no
/// camera data source yet (Valhalla doesn't carry cameras; OSM
/// `highway=speed_camera` nodes would be the open-data source), so this is
/// the alert *policy* only: when to warn, how far ahead.
public enum CameraKind: String, Sendable, CaseIterable {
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
