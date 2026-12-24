// Mac stand-in for the iPhone app: same routing, guidance and 127.0.0.1 server,
// with a simulated drive along a real Valhalla route instead of GPS.
//
//   navsim [from-lat,lon] [to-lat,lon] [--speed m/s] [--costing motorbike|car|bicycle|walk] [--en]
//          [--route-json file]   use a saved Valhalla /route response instead of fetching one
//          [--theme light|dark|auto]  watch theme (auto: light between sunrise and sunset)
//   navsim --replay trip-log.csv --route-json file [--reroute-to lat,lon [--route-cache dir]]
//          feeds a trip log's GPS fixes through guidance and prints what the watch would get.
//          With --reroute-to, a reroute fetches a new route from the fix to there, as the app
//          would (heading included), and the replay goes on with it
//   navsim --icons route.json...
//          prints the watch icon of every maneuver
//   navsim --request-body [from-lat,lon] [to-lat,lon] [--course degrees,accuracy,speed]
//          prints the Valhalla request the app would send from a fix with that course
//
// Build (from navapp/): swiftc -O Sources/Core/*.swift Tools/navsim/main.swift -o build/navsim
import Foundation

setvbuf(stdout, nil, _IONBF, 0)

var args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    defer { args.removeSubrange(i...(i + 1)) }
    return args[i + 1]
}
func flag(_ name: String) -> Bool {
    defer { args.removeAll { $0 == name } }
    return args.contains(name)
}
let speed = Double(option("--speed") ?? "12") ?? 12
let costing = OpenMapServices.Costing(rawValue: [
    "motorbike": "motor_scooter", "car": "auto", "bicycle": "bicycle", "walk": "pedestrian",
][option("--costing") ?? "motorbike"] ?? "motor_scooter") ?? .motorbike
let routeFile = option("--route-json")
let replayFile = option("--replay")
let rerouteOption = option("--reroute-to")
let routeCache = option("--route-cache")
let courseOption = option("--course")
let themeOption = option("--theme") ?? "auto"  // light | dark | auto (sunrise/sunset at the start)
let vietnamese = !flag("--en")
let language = vietnamese ? "vi-VN" : "en-US"
let showIcons = flag("--icons")
let showRequest = flag("--request-body")
let alphaCheck = flag("--alpha")

func coordinate(_ s: String?) -> Coordinate? {
    guard let parts = s?.split(separator: ","), parts.count == 2,
          let lat = Double(parts[0]), let lon = Double(parts[1]) else { return nil }
    return Coordinate(lat: lat, lon: lon)
}
// Default: Kim Mã → Lotte Center, Hà Nội
let from = coordinate(args.first) ?? Coordinate(lat: 21.0300, lon: 105.8190)
let to = coordinate(args.dropFirst().first) ?? Coordinate(lat: 21.0322, lon: 105.8126)

/// Point `distance` metres along the route, with a few metres of GPS-like jitter.
func position(on route: Route, at distance: Double) -> Coordinate {
    let cum = route.cumulative
    let i = max(0, (cum.firstIndex { $0 > distance } ?? cum.count - 1) - 1)
    let segLen = cum[i + 1] - cum[i]
    let t = segLen > 0 ? (distance - cum[i]) / segLen : 0
    let a = route.shape[i], b = route.shape[i + 1]
    let jitter = { Double.random(in: -0.00003...0.00003) }  // ~3 m
    return Coordinate(lat: a.lat + (b.lat - a.lat) * t + jitter(), lon: a.lon + (b.lon - a.lon) * t + jitter())
}

func json(_ object: Any, pretty: Bool = false) -> String {
    let data = try? JSONSerialization.data(withJSONObject: object, options: pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys])
    return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
}

/// Fetches a route with the app's request, printing it, or reads it from `routeCache` when it
/// was fetched before.
func fetchRoute(from: Coordinate, to: Coordinate, heading: Int?) async throws -> Route {
    let body = OpenMapServices.routeRequest(from: from, to: to, costing: costing, language: language, heading: heading)
    print("Valhalla request: " + json(body))
    let cached = routeCache.map {
        URL(fileURLWithPath: $0).appendingPathComponent(String(format: "route-%.6f,%.6f-%.6f,%.6f-%@-%@.json", from.lat, from.lon,
                                                               to.lat, to.lon, heading.map(String.init) ?? "any", language))
    }
    if let cached, let data = try? Data(contentsOf: cached) { return try OpenMapServices.parseRoute(data, language: language) }
    var request = URLRequest(url: OpenMapServices.valhallaURL)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (data, response) = try await URLSession.shared.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
        throw OpenMapServices.ServiceError(message: "Valhalla: " + String(decoding: data, as: UTF8.self))
    }
    if let cached { try? data.write(to: cached) }
    return try OpenMapServices.parseRoute(data, language: language)
}

/// Feeds the fixes of a trip log (`TripLog`) through guidance against `route`, as fast as
/// it can, and prints for each what the watch would be sent. Ends with the step switches,
/// the toCorner phases, the reroutes the app would have asked for (15s apart, as in the
/// app), the poll hints and how often the watch would poll by them.
/// - Parameter rerouteTo: where a reroute goes; without it the replay stays on `route`.
func replay(_ path: String, route first: Route, rerouteTo: Coordinate?) async throws {
    let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
    // Only fix rows are read, and they hold no quoted commas, so a plain split will do.
    let header = lines.first?.split(separator: ",", omittingEmptySubsequences: false).map(String.init) ?? []
    let columns = ["time", "event", "lat", "lon", "accuracy", "speed", "course", "detail"].map { header.firstIndex(of: $0) }
    guard columns.allSatisfy({ $0 != nil }) else { throw OpenMapServices.ServiceError(message: "Not a trip log: \(path)") }
    let index = columns.map { $0! }
    // Older logs have no speed or course accuracy.
    let accuracyIndex = (speed: header.firstIndex(of: "speed_accuracy"), course: header.firstIndex(of: "course_accuracy"))

    var route = first, generation = 1
    var guidance = Guidance(route: route)
    let ctx = WatchContext(vietnamese: vietnamese, light: false)
    var start: Date?, shown: Int?, lastReroute = -Double.infinity
    var switches: [String] = [], reroutes: [String] = [], polls: [Int: Int] = [:], backwards = 0, held = 0
    // toCorner phases, and how long each corner had been the next one when its phase began.
    // A step's phase ends at the corner; toCorner for it again (GPS jitter at the corner) is
    // counted apart: the watch stays on the step's full screen then.
    var phaseStep: Int?, phases: [String] = [], ended: Set<Int> = [], again = 0
    var atRoundabout = 0, misplaced = 0, minWait = Double.infinity
    var corner: Int?, cornerSince = 0.0
    // The watch asks again `poll` ms after each answer, plus ~0.08 s (measured on the rides).
    var nextPoll = 0.0, hint = 1000, watchPolls = 0

    func show(_ u: GuidanceUpdate, at offset: Double) {
        let step = WatchStep.step(u, routeGeneration: generation, ctx)
        let stepId = step["stepId"] as? Int ?? 0, toCorner = step["toCorner"] as? Int
        hint = step["poll"] as? Int ?? 0
        polls[hint, default: 0] += 1
        if u.held { held += 1 }
        if stepId / 1000 * 1000 + u.cornerIndex != corner {
            corner = stepId / 1000 * 1000 + u.cornerIndex
            cornerSince = offset
        }
        var note = ""
        if let shown, stepId != shown {
            if stepId < shown { backwards += 1 }
            // Ahead of the corner as intended, or only once past it (e.g. after a GPS gap).
            let at = u.cornerIndex < u.maneuverIndex ? String(format: "%.0f m", u.distanceToCorner) : "the corner"
            note = String(format: "  step %d -> %d at %@", shown, stepId, at)
            switches.append(String(format: "+%.0fs %d->%d at %@", offset, shown, stepId, at))
        }
        shown = stepId
        if (toCorner != nil) != (u.maneuverIndex > u.cornerIndex) { misplaced += 1 }
        if let toCorner {
            if route.maneuvers[u.cornerIndex].type == 26 { atRoundabout += 1 }
            if ended.contains(stepId) {
                again += 1
            } else if phaseStep != stepId {
                phaseStep = stepId
                minWait = min(minWait, offset - cornerSince)
                phases.append(String(format: "+%.0fs %d at %d m (%.0fs)", offset, stepId, toCorner, offset - cornerSince))
            }
        } else if let step = phaseStep {
            ended.insert(step)
            phaseStep = nil
        }
        if u.held { note += "  held" }
        print(String(format: "%5.0fs  %4d %4d  %6.0f m  %7.0f m  %@  %4d  %7.1f m  %5.2f  %5.0fs  %5d  %@%@", offset, stepId,
                     u.cornerIndex, u.distanceToManeuver, u.distanceToCorner,
                     toCorner.map { String(format: "%6d m", $0) } ?? "       -", u.icon.rawValue, u.distanceFromRoute,
                     (step["speed"] as? NSNumber)?.doubleValue ?? 0, u.remainingTime, hint, u.needsReroute ? "yes" : "no", note))
    }

    print(" time  step next  to shown  to corner  toCorner  icon  off-route  speed    left   poll  reroute")
    for line in lines.dropFirst() {
        let f = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard f.count > index.max()!, f[index[1]] == "fix", f[index[7]] != "skipped",
              let t = Double(f[index[0]]), let lat = Double(f[index[2]]), let lon = Double(f[index[3]]),
              let accuracy = Double(f[index[4]]), let speed = Double(f[index[5]]),
              let course = Double(f[index[6]]) else { continue }
        let speedAccuracy = accuracyIndex.speed.flatMap { $0 < f.count ? Double(f[$0]) : nil }
        let courseAccuracy = accuracyIndex.course.flatMap { $0 < f.count ? Double(f[$0]) : nil }
        let time = Date(timeIntervalSince1970: t)
        if start == nil {
            start = time
            guidance.startTime = time  // the route was requested from this fix
        }
        let offset = time.timeIntervalSince(start!)
        while nextPoll < offset {
            watchPolls += 1
            nextPoll += Double(hint) / 1000 + 0.08
        }
        // As the app takes them; without the accuracies, any valid speed and the course above 2 m/s.
        let here = Coordinate(lat: lat, lon: lon)
        let validCourse = course >= 0 && speed > 2 && (courseAccuracy.map { $0 >= 0 && $0 < 45 } ?? true)
        let validSpeed = speed >= 0 && (speedAccuracy.map { $0 >= 0 && $0 < 3 } ?? true)
        guard var u = guidance.update(here, accuracy: accuracy, course: validCourse ? course : nil,
                                      speed: validSpeed ? speed : nil, reportedSpeed: speed, time: time) else { break }
        show(u, at: offset)
        if u.needsReroute, offset - lastReroute > 15 {
            lastReroute = offset
            reroutes.append(String(format: "+%.0fs", offset))
            print("REROUTE")
            if let rerouteTo {
                do {
                    // A course of unknown accuracy (older logs) counts as good
                    let heading = OpenMapServices.heading(course: course, courseAccuracy: courseAccuracy ?? 0, speed: speed)
                    route = try await fetchRoute(from: here, to: rerouteTo, heading: heading)
                    print(String(format: "New route: %.0f m, %.0fs, %d maneuvers", route.totalLength, route.totalTime,
                                 route.maneuvers.count))
                    let next = Guidance(route: route)
                    next.speed = guidance.speed
                    next.startTime = time
                    guidance = next
                    generation += 1
                    // The app hands the fix it rerouted from to the new route at once.
                    guard let first = guidance.update(here, accuracy: accuracy, course: validCourse ? course : nil,
                                                      speed: validSpeed ? speed : nil, reportedSpeed: speed,
                                                      time: time) else { break }
                    u = first
                    show(u, at: offset)
                } catch {
                    print("Reroute failed: \(error.localizedDescription)")
                }
            }
        }
        if u.arrived {
            print("Arrived.")
            break
        }
    }
    print("Step switches (distance to the corner): " + (switches.isEmpty ? "none" : switches.joined(separator: ", ")))
    print("Shown step went back \(backwards) times")
    print("toCorner phases (step, distance to the corner when it began, time since that corner became the next one): "
          + (phases.isEmpty ? "none" : phases.joined(separator: ", ")))
    print(String(format: "Phases at a roundabout: %d; toCorner without a step ahead of its corner or the other way round: %d; "
                 + "shortest wait for a phase: %@; toCorner again after a phase ended: %d", atRoundabout, misplaced,
                 minWait.isFinite ? String(format: "%.1fs", minWait) : "-", again))
    print("Fixes held (not placed on the route): \(held)")
    print("Reroutes requested: " + (reroutes.isEmpty ? "none" : reroutes.joined(separator: ", ")))
    print("Poll hints: " + polls.keys.sorted().map { "\($0) ms ×\(polls[$0]!)" }.joined(separator: ", "))
    print("Watch polls by the hints: \(watchPolls)")
}

if showIcons {
    for file in args {
        do {
            let route = try OpenMapServices.parseRoute(Data(contentsOf: URL(fileURLWithPath: file)))
            print("== \(file)")
            for (i, m) in route.maneuvers.enumerated() {
                let turn = m.type == 26 ? Route.turn(at: m, shape: route.shape, cumulative: route.cumulative) : nil
                let ring = m.type == 26 ? String(format: " (turns %@, exit %d)", turn.map { String(format: "%.0f°", $0) } ?? "?",
                                                 m.roundaboutExitCount ?? 0) : ""
                print(String(format: "%3d  type %2d -> %2d %@%@  %@", i, m.type, route.icons[i].rawValue,
                             "\(route.icons[i])", ring, m.instruction))
            }
        } catch {
            print("\(file): \(error.localizedDescription)")
        }
    }
    exit(0)
}

if alphaCheck {
    // Alpha-feature + core self-check (`navsim --alpha`): no network required.
    // Exits 0 only if every check passes.
    var failures = 0
    func check(_ ok: Bool, _ label: String) {
        print("\(ok ? "ok  " : "FAIL") \(label)")
        if !ok { failures += 1 }
    }

    // 1. Speed-limit parsing: adjacent edges merge, 255 unlimited sentinel ignored,
    //    begin_shape_index / end_shape_index align onto route.cumulative.
    let trace = Data(#"""
    {"edges":[
      {"speed_limit":60,"length":0.3,"begin_shape_index":0,"end_shape_index":1},
      {"speed_limit":60,"length":0.8,"begin_shape_index":1,"end_shape_index":2},
      {"speed_limit":255,"length":0.25},
      {"speed_limit":30,"length":1.5}
    ]}
    """#.utf8)
    let cum = [0.0, 310.0, 1110.0]
    let segments = (try? SpeedLimitSegment.parse(traceAttributes: trace, cumulative: cum)) ?? []
    check(segments == [SpeedLimitSegment(startM: 0, endM: 1110, limitKmh: 60),
                       SpeedLimitSegment(startM: 1110, endM: 1360, limitKmh: 0),
                       SpeedLimitSegment(startM: 1360, endM: 2860, limitKmh: 30)],
          "trace_attributes merges adjacent limits, filters 255, and aligns shape indices: \(segments)")
    check(segments.speedLimit(atAlongM: 0) == 60, "limit at 0 m is 60")
    check(segments.speedLimit(atAlongM: 1200) == 0, "limit at 1200 m (255 sentinel) is unknown (0)")
    check(segments.speedLimit(atAlongM: 1500) == 30, "limit at 1500 m is 30")
    check(segments.speedLimit(atAlongM: 99999) == 30, "limit past the end is the last segment's")
    check(abs(segments.segmentLengthM(atAlongM: 900) - 1110) < 0.01,
          "merged zone length at 900 m is 1110 m (>= longSegmentMinM)")
    check(segments.segmentRemainingM(atAlongM: 900) == 210, "segment remaining at 900 m is 210 m")

    // 2. SpeedAlert defaults (+5 km/h buffer) and states.
    check(SpeedAlert.defaultMarginKmh == 5, "default speeding margin is +5 km/h")
    check(SpeedAlert.state(speedKmh: 50, limitKmh: 50) == .ok, "50 in a 50 is ok")
    check(SpeedAlert.state(speedKmh: 51, limitKmh: 50) == .speeding, "51 in a 50 (margin 0) is speeding")
    check(SpeedAlert.state(speedKmh: 53, limitKmh: 50, marginKmh: 5) == .overLimit, "53 in a 50 (margin 5) is overLimit")
    check(SpeedAlert.state(speedKmh: 56, limitKmh: 50, marginKmh: 5) == .speeding, "56 in a 50 (margin 5) is speeding")
    check(SpeedAlert.state(speedKmh: 90, limitKmh: 0) == .unknown, "no limit is unknown")

    // 3. CameraAlert distances & due checks.
    check(CameraAlert.alertDistanceM(speedKmh: 30) == 150, "camera Auto distance at 30 km/h clamps to 150 m")
    check(abs(CameraAlert.alertDistanceM(speedKmh: 60) - 250) < 0.01, "camera Auto distance at 60 km/h is 250 m")
    check(CameraAlert.alertDistanceM(speedKmh: 200) == 500, "camera Auto distance at 200 km/h clamps to 500 m")
    check(CameraAlert.isDue(distanceM: 200, speedKmh: 60), "camera due at 200 m / 60 km/h")
    check(!CameraAlert.isDue(distanceM: 400, speedKmh: 60), "camera not due at 400 m / 60 km/h")
    check(!CameraAlert.isDue(distanceM: -1, speedKmh: 60), "passed camera is not due")

    // 4. Sustained speeding tracker.
    func at(_ s: Double) -> Date { Date(timeIntervalSince1970: s) }
    var tracker = SustainedSpeedingTracker()
    var flashing = false
    for s in 0...9 { flashing = tracker.update(speedKmh: 60, limitKmh: 50, at: at(Double(s))) }
    check(!flashing, "sustained: not flashing at 9 s over")
    flashing = tracker.update(speedKmh: 60, limitKmh: 50, at: at(10))
    check(flashing, "sustained: flashing at 10 s over")
    _ = tracker.update(speedKmh: 45, limitKmh: 50, at: at(11))
    flashing = tracker.update(speedKmh: 60, limitKmh: 50, at: at(12))
    check(flashing, "sustained: 1 s dip tolerated, still flashing")
    _ = tracker.update(speedKmh: 45, limitKmh: 50, at: at(13))
    _ = tracker.update(speedKmh: 45, limitKmh: 50, at: at(16))
    flashing = tracker.update(speedKmh: 60, limitKmh: 50, at: at(17))
    check(!flashing, "sustained: long dip re-arms, not flashing on return")
    var instant = SustainedSpeedingTracker(requiredSeconds: 0)
    check(instant.update(speedKmh: 60, limitKmh: 50, at: at(20)), "sustained: required 0 flashes on first over sample")
    check(!instant.update(speedKmh: 60, limitKmh: 0, at: at(21)), "sustained: unknown limit never flashes")

    // 5. Camera dataset decoding (defensive unknown kind -> .other) & directional matching.
    let datasetJSON = Data(#"""
    {"generated":"2026-12-15T00:00:00+00:00","bbox":[20.9,105.6,21.25,106.1],
     "source":"OpenStreetMap via Overpass API (ODbL)","cameras":[
      {"id":"osm:node:1","lat":21.0,"lon":105.805,"kind":"speed","dir_deg":90,"source":"osm"},
      {"id":"osm:node:2","lat":21.001,"lon":105.805,"kind":"future_unknown_kind","dir_deg":90,"source":"osm"},
      {"id":"osm:node:3","lat":21.0,"lon":105.815,"kind":"redLightSpeed","dir_deg":270,"source":"osm"}]}
    """#.utf8)
    let dataset = try? JSONDecoder().decode(CameraDataset.self, from: datasetJSON)
    check(dataset?.cameras.count == 3 && dataset?.cameras[1].kind == .other,
          "camera dataset decodes unknown kind defensively as .other")
    // Divided-road check: pin sits closer to westbound segment (y=+0.00015), eastbound segment matches dir_deg=90.
    let dualRoad = Route(
        shape: [
            Coordinate(lat: 21.00015, lon: 105.82),
            Coordinate(lat: 21.00015, lon: 105.80),
            Coordinate(lat: 21.00000, lon: 105.80),
            Coordinate(lat: 21.00000, lon: 105.82),
        ],
        maneuvers: [],
        totalTime: 300,
        cameraPins: [CameraPin(id: "dual:east", lat: 21.00012, lon: 105.81, kind: .speed, dirDeg: 90, source: "test")]
    )
    let dualMatched = dualRoad.cameraPins.alerts(on: dualRoad)
    check(dualMatched.count == 1 && dualMatched[0].alongM > 2500,
          "camera direction filter picks matching carriageway despite closer opposite segment")

    let eastRoute = Route(shape: [Coordinate(lat: 21, lon: 105.80), Coordinate(lat: 21, lon: 105.81),
                                  Coordinate(lat: 21, lon: 105.82)],
                          maneuvers: [], totalTime: 300)
    let matched = dataset?.cameras.alerts(on: eastRoute) ?? []
    check(matched.count == 1 && matched.first?.pin.id == "osm:node:1",
          "camera matching keeps only the on-route, right-direction pin (got \(matched.map(\.pin.id)))")
    check(abs((matched.first?.alongM ?? -1) - 520) < 5,
          "camera along-route distance ≈520 m (got \(matched.first?.alongM ?? -1))")
    check((matched.first?.distanceFromRouteM ?? 99) < 1, "camera on the route line (<1 m off)")

    // 6. Guidance holding clears alerts; WatchStep poll slows stationary camera alerts; WatchContext carries sound.
    let baseStep = GuidanceUpdate(
        maneuver: ValhallaManeuver(type: 1, instruction: "Go", verbalTransitionAlertInstruction: nil,
                                   streetNames: nil, beginStreetNames: nil, roundaboutExitCount: nil,
                                   beginShapeIndex: 0, endShapeIndex: 1, length: 1.0, time: 60),
        icon: .straight, maneuverIndex: 1, distanceToManeuver: 500, cornerIndex: 1, distanceToCorner: 500,
        remainingDistance: 1000, remainingTime: 90, distanceFromRoute: 2, along: 100,
        speed: 0, speedLimitKmh: 0, alertKind: 1, alertDistM: 200,
        fixTime: at(100), arrived: false, needsReroute: false, held: false
    )
    let heldStep = baseStep.holding(at: at(105), distanceFromRoute: 60, needsReroute: true)
    check(heldStep.speedLimitKmh == 0 && heldStep.alertKind == 0 && heldStep.alertDistM == 0,
          "GuidanceUpdate.holding clears stale speed limit and camera alerts")
    check(WatchStep.poll(baseStep) == 3000, "stationary camera-only step polls at 3000 ms")
    let ctxFields = WatchContext(vietnamese: true, light: false, automaticTheme: true, sound: false).fields
    check((ctxFields["sound"] as? Bool) == false, "WatchContext.fields carries sound preference")

    // 7. Polyline encode/decode round-trip, fewestTurns rush-hour guard, and valhallaText trimming.
    let coords = [Coordinate(lat: 21.028511, lon: 105.804817), Coordinate(lat: 21.031245, lon: 105.819123)]
    let reDecoded = Polyline.decode(Polyline.encode(coords))
    check(reDecoded.count == 2 && abs(reDecoded[0].lat - coords[0].lat) < 1e-5 && abs(reDecoded[1].lon - coords[1].lon) < 1e-5,
          "Polyline.encode round-trips through Polyline.decode")
    let detourRef = Route(shape: coords, maneuvers: [
        ValhallaManeuver(type: 10, instruction: "L1", verbalTransitionAlertInstruction: nil, streetNames: nil, beginStreetNames: nil, roundaboutExitCount: nil, beginShapeIndex: 0, endShapeIndex: 1, length: 1, time: 60),
        ValhallaManeuver(type: 15, instruction: "R1", verbalTransitionAlertInstruction: nil, streetNames: nil, beginStreetNames: nil, roundaboutExitCount: nil, beginShapeIndex: 0, endShapeIndex: 1, length: 1, time: 60),
        ValhallaManeuver(type: 10, instruction: "L2", verbalTransitionAlertInstruction: nil, streetNames: nil, beginStreetNames: nil, roundaboutExitCount: nil, beginShapeIndex: 0, endShapeIndex: 1, length: 1, time: 60),
    ], totalTime: 240)
    let suspiciouslyFastAlt = Route(shape: coords, maneuvers: [], totalTime: 180)
    check(OpenMapServices.fewestTurns(detourRef, among: [suspiciouslyFastAlt]).totalTime == 240,
          "fewestTurns ignores faster alternatives when reference likely avoided a time-restricted road")
    let verboseM = ValhallaManeuver(
        type: 6, instruction: "Turn right onto Kim Ma to stay in Ba Dinh. Continue onto Lieu Giai.",
        verbalTransitionAlertInstruction: "Turn right onto Kim Ma to stay in Ba Dinh.",
        streetNames: nil, beginStreetNames: nil, roundaboutExitCount: nil,
        beginShapeIndex: 0, endShapeIndex: 1, length: 0.5, time: 30
    )
    check(InstructionText.valhallaText(verboseM) == "Turn right onto Kim Ma",
          "valhallaText drops trailing 'to stay in...' clause")

    // 8. MapLinkParser: Google Maps, Apple Maps, OSM, geo:, raw coordinates, and pebbleopennav://.
    func near(_ a: Coordinate?, _ lat: Double, _ lon: Double, tol: Double = 1e-4) -> Bool {
        guard let a else { return false }
        return abs(a.lat - lat) < tol && abs(a.lon - lon) < tol
    }
    let gmPlace = MapLinkParser.parse(
        "https://www.google.com/maps/place/Ph%E1%BB%9F+B%C3%A1t+%C4%90%C3%A0n/@21.0310,105.8400,17z/data=!3m1!4b1!4m6!3m5!1s0x0:0x0!8m2!3d21.0333!4d105.8455!16s%2Fg"
    )
    check(near(gmPlace?.coordinate, 21.0333, 105.8455) && gmPlace?.isExactPin == true && gmPlace?.label == "Phở Bát Đàn",
          "Google /place/ prefers !3d!4d over @viewport and decodes UTF-8 Vietnamese label (got \(String(describing: gmPlace)))")

    let gmDir = MapLinkParser.parse(
        "https://www.google.com/maps/dir/21.0000,105.8000/Lotte+Center/@21.02,105.81,14z/data=!4m9!4m8!1m3!2m2!1d105.8!2d21.0!1m3!2m2!1d105.8126!2d21.0322!3d21.0100!4d105.8100!3d21.0322!4d105.8126"
    )
    check(near(gmDir?.coordinate, 21.0322, 105.8126) && gmDir?.isExactPin == true && gmDir?.label == "Lotte Center",
          "Google /dir/ picks last !3d!4d pair and destination label (got \(String(describing: gmDir)))")

    let gmPath = MapLinkParser.parse("https://www.google.com/maps/search/21.0285,+105.8542")
    check(near(gmPath?.coordinate, 21.0285, 105.8542) && gmPath?.isExactPin == true,
          "Google /maps/search/<lat>,<lon> path pin (got \(String(describing: gmPath)))")
    let gmDirPath = MapLinkParser.parse("https://www.google.com/maps/dir//21.0285,105.8542/")
    check(near(gmDirPath?.coordinate, 21.0285, 105.8542),
          "Google /maps/dir//<lat>,<lon> path destination (got \(String(describing: gmDirPath)))")

    let shareText = MapLinkParser.parse("Phở Thìn\n13 P. Lò Đúc, Phạm Đình Hổ, Hai Bà Trưng, Hà Nội, Vietnam\nhttps://maps.app.goo.gl/abc123")
    check(shareText?.lookupQueries == ["13 Lò Đúc", "Phở Thìn"],
          "Share text: street first, then business name, never the whole text (got \(String(describing: shareText?.lookupQueries)))")
    // A real maps.app.goo.gl link redirects to a ?q= with name and address and no coordinates.
    let realShort = MapLinkParser.parse("https://www.google.com/maps?q=S%E1%BA%BB+Caf%C3%A9,+22+Ng.+279+P.+Gi%E1%BA%A3ng+V%C3%B5,+%C3%94+Ch%E1%BB%A3+D%E1%BB%ABa,+H%C3%A0+N%E1%BB%99i&ftid=0x3135ab0c1b75a3b5:0xbe571fdc09e7e2cf&entry=gps")
    check(realShort?.coordinate == nil && realShort?.lookupQueries == ["22/279 Giảng Võ", "Sẻ Café"],
          "Resolved short link: no coordinates, alley as 22/279, then name from q= (got \(String(describing: realShort?.lookupQueries)))")
    check(ParsedMapLink.normalizedStreet("22 Ngõ 279 Giảng Võ") == "22/279 Giảng Võ", "ngõ → house/ngõ")
    check(ParsedMapLink.normalizedStreet("5B Ngách 12 Ngõ 34 Phố Tây Sơn") == "5B/12/34 Phố Tây Sơn", "ngách + ngõ → house/ngách/ngõ")
    check(ParsedMapLink.normalizedStreet("13 P. Lò Đúc") == "13 Lò Đúc", "P. prefix dropped from a plain street")
    check(ParsedMapLink.normalizedStreet("13 Lò Đúc") == "13 Lò Đúc", "A street without a prefix is unchanged")
    check(realShort?.displayName == "Sẻ Café" && realShort?.displayAddress == "22 Ng. 279 P. Giảng Võ, Ô Chợ Dừa, Hà Nội",
          "Place shows the sender's name and full address, with the house number (got \(String(describing: realShort?.displayName)) / \(String(describing: realShort?.displayAddress)))")
    let streetOnly = MapLinkParser.parse("269 P. Giảng Võ, Ô Chợ Dừa, Hà Nội\nhttps://maps.app.goo.gl/x")
    check(streetOnly?.displayName == "269 Giảng Võ" && streetOnly?.lookupQueries == ["269 Giảng Võ"],
          "Address-only share names the place by street and number (got \(String(describing: streetOnly?.displayName)))")
    let nameOnly = MapLinkParser.parse("https://www.google.com/maps/place/Lotte+Center+Hanoi/")
    check(nameOnly?.lookupQueries == ["Lotte Center Hanoi"], "Place link with a name only searches the name")
    let near1 = OpenMapServices.Place(name: "Far", detail: "", coordinate: Coordinate(lat: 21.0400, lon: 105.8542))
    let near2 = OpenMapServices.Place(name: "Close", detail: "", coordinate: Coordinate(lat: 21.0286, lon: 105.8543))
    let pin = Coordinate(lat: 21.0285, lon: 105.8542)
    check(LinkLookup.pick(from: [near1, near2], near: pin)?.name == "Close", "LinkLookup picks the hit nearest the link's pin")
    check(LinkLookup.pick(from: [near1], near: pin) == nil, "LinkLookup rejects a hit far from the pin: coordinates win")
    let streetHit = OpenMapServices.Place(name: "Giảng Võ", detail: "Hà Nội", coordinate: Coordinate(lat: 21.0285, lon: 105.8542))
    let exactHit = OpenMapServices.Place(name: "22/279 Giảng Võ", detail: "Hà Nội", coordinate: Coordinate(lat: 21.0286, lon: 105.8542))
    check(LinkLookup.pick(from: [streetHit, exactHit], near: nil, houseNumber: "22/279")?.name == "22/279 Giảng Võ",
          "A hit carrying the house number beats an earlier street-level hit")
    check(LinkLookup.pick(from: [streetHit], near: nil, houseNumber: "22/279") == nil, "A street-only hit has no house number")
    check(LinkLookup.pick(from: [OpenMapServices.Place(name: "122/279 Giảng Võ", detail: "", coordinate: pin)], near: nil, houseNumber: "22/279") == nil,
          "22/279 is not found inside 122/279")
    check(LinkLookup.houseNumber(in: "22/279 Giảng Võ") == "22/279" && LinkLookup.houseNumber(in: "269 Giảng Võ") == "269"
          && LinkLookup.houseNumber(in: "Sẻ Café") == nil && LinkLookup.houseNumber(in: "7-Eleven") == nil,
          "houseNumber(in:) reads the leading number only")
    check(LinkLookup.pick(from: [near1], near: nil)?.name == "Far", "LinkLookup without coordinates takes the first hit")

    let numberedBiz = MapLinkParser.parse("https://www.google.com/maps?q=7-Eleven,+13+P.+L%C3%B2+%C4%90%C3%BAc,+H%C3%A0+N%E1%BB%99i")
    check(numberedBiz?.displayName == "7-Eleven" && numberedBiz?.lookupQueries == ["13 Lò Đúc", "7-Eleven"],
          "Numbered business name splits cleanly from address (got \(String(describing: numberedBiz?.lookupQueries)))")
    let hcmcWard = MapLinkParser.parse("https://www.google.com/maps?q=Qu%C3%A1n+ABC,+Ph%C6%B0%E1%BB%9Dng+7,+Qu%E1%BA%ADn+3,+TP.+HCM")
    check(hcmcWard?.lookupQueries == ["Quán ABC"],
          "HCMC ward number is not mistaken for a street address (got \(String(describing: hcmcWard?.lookupQueries)))")
    let chatWithResolved = MapLinkParser.parse("Tối nay ra đây nhé\nhttps://www.google.com/maps?q=S%E1%BA%BB+Caf%C3%A9,+22+Ng.+279+P.+Gi%E1%BA%A3ng+V%C3%B5,+H%C3%A0+N%E1%BB%99i")
    check(chatWithResolved?.displayName == "Sẻ Café" && chatWithResolved?.lookupQueries == ["22/279 Giảng Võ", "Sẻ Café"],
          "Single chat line does not override resolved URL label (got \(String(describing: chatWithResolved?.lookupQueries)))")
    let chatForward = MapLinkParser.parse("Tối nay ra đây nhé\nPhở Thìn\n13 P. Lò Đúc, Hà Nội\nhttps://maps.app.goo.gl/abc")
    check(chatForward?.displayName == "Phở Thìn" && chatForward?.lookupQueries == ["13 Lò Đúc", "Phở Thìn"],
          "Forwarded chat message finds address line and the name above it (got \(String(describing: chatForward?.lookupQueries)))")
    check(ParsedMapLink.normalizedStreet("Số 27 ngõ 289 Giảng Võ") == "27/289 Giảng Võ", "Leading Số is stripped before alley normalization")
    check(ParsedMapLink.normalizedStreet("22 ngõ 279 ngách 5 Giảng Võ") == "22/5/279 Giảng Võ", "Reversed ngõ/ngách order normalizes to house/ngách/ngõ")
    check(ParsedMapLink.normalizedStreet("Ngõ 279 P. Giảng Võ") == "Ngõ 279 Giảng Võ", "Alley-only address drops P. prefix")
    check(shareText?.addressCity == "Hà Nội" && realShort?.addressCity == "Hà Nội",
          "addressCity extracts city while dropping trailing country (got \(String(describing: shareText?.addressCity)))")
    let ngoHit = OpenMapServices.Place(name: "27 Ngõ 289 Giảng Võ", detail: "Hà Nội", coordinate: pin)
    let wrongNgoHit = OpenMapServices.Place(name: "127 Ngõ 289 Giảng Võ", detail: "Hà Nội", coordinate: pin)
    let alleyOnlyHit = OpenMapServices.Place(name: "Ngõ 289 Giảng Võ", detail: "Hà Nội", coordinate: pin)
    check(LinkLookup.pick(from: [alleyOnlyHit, ngoHit], near: nil, houseNumber: "27/289")?.name == "27 Ngõ 289 Giảng Võ",
          "Slash house number 27/289 matches '27 Ngõ 289' hit")
    check(LinkLookup.pick(from: [wrongNgoHit], near: nil, houseNumber: "27/289") == nil,
          "27/289 does not match 127 Ngõ 289")
    check(LinkLookup.pick(from: [near1], near: pin, tolerance: 1_500)?.name == "Far",
          "LinkLookup.pick honors custom tolerance for street-anchored business lookup")

    let memoria = MapLinkParser.parse("Memoria Caffè & Bistro\n47 Ng. 84 P. Ngọc Khánh, Giảng Võ, Hà Nội\nhttps://maps.app.goo.gl/mem")
    check(memoria?.businessName == "Memoria Caffè & Bistro"
          && memoria?.shortBusinessName == "Memoria Caffè"
          && memoria?.roadName == "Ngọc Khánh"
          && memoria?.alleyQuery == "Ngõ 84 Ngọc Khánh",
          "Memoria Caffè parses businessName, shortBusinessName, roadName, alleyQuery (got \(String(describing: memoria?.businessName)) / \(String(describing: memoria?.shortBusinessName)) / \(String(describing: memoria?.roadName)) / \(String(describing: memoria?.alleyQuery)))")
    let wrongRoadHit = OpenMapServices.Place(name: "Quảng Khánh", detail: "Tây Hồ, Hà Nội", coordinate: pin)
    let rightRoadHit = OpenMapServices.Place(name: "Ngõ 84 Phố Ngọc Khánh", detail: "Ba Đình, Hà Nội", coordinate: pin)
    let loDucAsciiHit = OpenMapServices.Place(name: "13 Lo Duc, Hanoi", detail: "", coordinate: pin)
    check(!LinkLookup.matchesRoad("Ngọc Khánh", in: wrongRoadHit), "Quảng Khánh does not match Ngọc Khánh")
    check(LinkLookup.matchesRoad("Ngọc Khánh", in: rightRoadHit), "Ngõ 84 Phố Ngọc Khánh matches Ngọc Khánh")
    check(LinkLookup.matchesRoad("Lò Đúc", in: loDucAsciiHit), "matchesRoad folds Vietnamese đ → d")
    check(LinkLookup.pick(from: [wrongRoadHit], near: nil, road: "Ngọc Khánh") == nil,
          "LinkLookup.pick(..., road:) rejects wrong road name")
    check(LinkLookup.matchesBusinessName("Memoria Caffè & Bistro", in: OpenMapServices.Place(name: "Memoria Caffe", detail: "", coordinate: pin)),
          "matchesBusinessName matches Memoria Caffè & Bistro ↔ Memoria Caffe")
    check(LinkLookup.matchesBusinessName("Book Coffee Shop", in: OpenMapServices.Place(name: "Book Coffee Shop", detail: "", coordinate: pin)),
          "matchesBusinessName matches Book Coffee Shop")
    check(LinkLookup.matchesBusinessName("Phở Thìn", in: OpenMapServices.Place(name: "Phở Thìn 13 Lò Đúc", detail: "", coordinate: pin)),
          "matchesBusinessName matches Phở Thìn ↔ Phở Thìn 13 Lò Đúc")
    check(LinkLookup.matchesBusinessName("7-Eleven", in: OpenMapServices.Place(name: "7-Eleven", detail: "", coordinate: pin)),
          "matchesBusinessName matches 7-Eleven")
    check(!LinkLookup.matchesBusinessName("Sẻ Café", in: OpenMapServices.Place(name: "Giảng Võ", detail: "", coordinate: pin)),
          "matchesBusinessName rejects Sẻ Café ↔ Giảng Võ")
    check(!LinkLookup.matchesBusinessName("Sẻ Café", in: OpenMapServices.Place(name: "Highlands Coffee", detail: "", coordinate: pin)),
          "matchesBusinessName rejects Sẻ Café ↔ Highlands Coffee")
    check(!LinkLookup.matchesBusinessName("Phở Thìn", in: OpenMapServices.Place(name: "Phở Bát Đàn", detail: "", coordinate: pin)),
          "matchesBusinessName rejects Phở Thìn ↔ Phở Bát Đàn")
    let phoHue = MapLinkParser.parse("10 Phố Huế, Hai Bà Trưng, Hà Nội\nhttps://maps.app.goo.gl/ph")
    check(phoHue?.roadName == "Phố Huế", "roadName preserves Phố Huế (got \(String(describing: phoHue?.roadName)))")
    let taySon = MapLinkParser.parse("5B Ngách 12 Ngõ 34 Phố Tây Sơn, Hà Nội\nhttps://maps.app.goo.gl/ts")
    check(taySon?.roadName == "Tây Sơn" && taySon?.alleyQuery == "Ngõ 34 Phố Tây Sơn",
          "roadName drops Phố on multi-word Tây Sơn and builds alleyQuery (got \(String(describing: taySon?.roadName)) / \(String(describing: taySon?.alleyQuery)))")
    check(MapLinkParser.parse("Veggie Castle - Buffet Chay\nhttps://maps.app.goo.gl/v")?.shortBusinessName == "Veggie Castle",
          "shortBusinessName splits on ' - '")
    check(MapLinkParser.parse("Taco Nón Lá (cs1)\nhttps://maps.app.goo.gl/t")?.shortBusinessName == "Taco Nón Lá",
          "shortBusinessName splits on ' ('")
    check(MapLinkParser.parse("7-Eleven\nhttps://maps.app.goo.gl/7")?.shortBusinessName == nil,
          "shortBusinessName keeps 7-Eleven intact")
    check(MapLinkParser.parse("AT & T\nhttps://maps.app.goo.gl/a")?.shortBusinessName == nil,
          "shortBusinessName does not shorten AT & T (< 4 chars before ' & ')")
    let numberedLineBiz = MapLinkParser.parse("Bún đậu Tuấn Trọc (Cơ sở 2)\n15 P. Ngọc Khánh, Hà Nội\nhttps://maps.app.goo.gl/bd")
    check(numberedLineBiz?.businessName == "Bún đậu Tuấn Trọc (Cơ sở 2)"
          && numberedLineBiz?.shortBusinessName == "Bún đậu Tuấn Trọc"
          && numberedLineBiz?.roadName == "Ngọc Khánh",
          "Business name with digit does not swallow following address line (got \(String(describing: numberedLineBiz?.businessName)) / \(String(describing: numberedLineBiz?.roadName)))")

    let coffeLa = MapLinkParser.parse("https://www.google.com/maps?q=s%E1%BB%91+nh%C3%A0+101+Coffe+L%C3%A1,+ng%C3%A1ch+3+Ng.+84+P.+Ng%E1%BB%8Dc+Kh%C3%A1nh,+Gi%E1%BA%A3ng+V%C3%B5,+H%C3%A0+N%E1%BB%99i+100000&ftid=0x3135ab0057a0e691:0xca07a26a026a4317&entry=gps")
    check(coffeLa?.businessName == "số nhà 101 Coffe Lá"
          && coffeLa?.shortBusinessName == "Coffe Lá"
          && coffeLa?.normalizedAddressStreet == "Ngách 3 Ngõ 84 Ngọc Khánh"
          && coffeLa?.roadName == "Ngọc Khánh"
          && coffeLa?.alleyQuery == "Ngõ 84 Ngọc Khánh"
          && coffeLa?.addressCity == "Hà Nội",
          "Real Coffe Lá short link splits name, alley-only street, roadName, alleyQuery, and postal-stripped city (got \(String(describing: coffeLa?.businessName)) / \(String(describing: coffeLa?.shortBusinessName)) / \(String(describing: coffeLa?.normalizedAddressStreet)) / \(String(describing: coffeLa?.roadName)) / \(String(describing: coffeLa?.alleyQuery)) / \(String(describing: coffeLa?.addressCity)))")
    check(ParsedMapLink.normalizedStreet("Ngõ 84 Ngách 3 P. Ngọc Khánh") == "Ngách 3 Ngõ 84 Ngọc Khánh",
          "Reversed alley-only ngõ + ngách normalizes cleanly")
    check(ParsedMapLink.normalizedStreet("Ngách 3 P. Ngọc Khánh") == "Ngách 3 Ngọc Khánh",
          "Single ngách alley-only drops P. prefix")
    check(LinkLookup.matchesBusinessName("Coffe Lá", in: OpenMapServices.Place(name: "Coffee Lá", detail: "", coordinate: pin)),
          "matchesBusinessName treats coffe as generic so Coffe Lá matches Coffee Lá")
    check(MapLinkParser.parse("22, Ngõ 279 P. Giảng Võ, Hà Nội\nhttps://maps.app.goo.gl/z")?.businessName == nil,
          "Bare house number before comma is not mistaken for a business name")

    let motChut = MapLinkParser.parse("https://maps.google.com?q=M%E1%BB%99t+Ch%C3%BAt+cafe+%26+work,+5/33+Ng.+84+P.+Ng%E1%BB%8Dc+Kh%C3%A1nh,+Gi%E1%BA%A3ng+V%C3%B5,+H%C3%A0+N%E1%BB%99i&ftid=0x3135ab00699a0a2b:0xa4a46bb6c66d7a8e&entry=gps")
    check(motChut?.businessName == "Một Chút cafe & work"
          && motChut?.shortBusinessName == "Một Chút cafe"
          && motChut?.normalizedAddressStreet == "5/33/84 Ngọc Khánh"
          && motChut?.roadName == "Ngọc Khánh"
          && motChut?.alleyQuery == "Ngõ 84 Ngọc Khánh"
          && motChut?.addressWard == "Giảng Võ"
          && motChut?.addressCity == "Hà Nội",
          "Một Chút slash house number parses cleanly (got \(String(describing: motChut?.businessName)) / \(String(describing: motChut?.shortBusinessName)) / \(String(describing: motChut?.normalizedAddressStreet)) / \(String(describing: motChut?.roadName)) / \(String(describing: motChut?.alleyQuery)) / \(String(describing: motChut?.addressWard)) / \(String(describing: motChut?.addressCity)))")
    check(LinkLookup.matchesCity("Hà Nội", in: OpenMapServices.Place(name: "Memoria Caffe", detail: "47 84 Ngoc Khanh Lane, Giang Vo, Hanoi", coordinate: pin)),
          "matchesCity matches Hà Nội against Hanoi")
    check(LinkLookup.pick(from: [OpenMapServices.Place(name: "Memoria Caffe", detail: "47 84 Ngoc Khanh Lane, Giang Vo", coordinate: pin)],
                          near: nil, houseNumber: "47/84", road: "Ngọc Khánh") != nil,
          "47/84 matches Apple Maps '47 84 Ngoc Khanh Lane, Giang Vo'")
    check(LinkLookup.pick(from: [OpenMapServices.Place(name: "Một Chút cafe & work", detail: "5/33 84 Ngoc Khanh Lane, Giang Vo", coordinate: pin)],
                          near: nil, houseNumber: "5/33/84", road: "Ngọc Khánh") != nil,
          "5/33/84 matches Apple Maps '5/33 84 Ngoc Khanh Lane, Giang Vo'")

    let vuiLa = MapLinkParser.parse("https://maps.google.com?q=Vui+l%C3%A0+c%C3%A0+ph%C3%AA,+P.+Kim+M%C3%A3/4+Ng%C3%B5+371+-+Kim+M%C3%A3,+Gi%E1%BA%A3ng+V%C3%B5,+H%C3%A0+N%E1%BB%99i+000084&ftid=0x3135ab73015301f3:0xf1e85ae73f7dfa6b&entry=gps")
    check(vuiLa?.businessName == "Vui là cà phê"
          && vuiLa?.normalizedAddressStreet == "4/371 Kim Mã"
          && vuiLa?.roadName == "Kim Mã"
          && vuiLa?.alleyQuery == "Ngõ 371 Kim Mã"
          && vuiLa?.addressWard == "Giảng Võ"
          && vuiLa?.addressCity == "Hà Nội",
          "Vui là cà phê road-slash alley parses cleanly (got \(String(describing: vuiLa?.businessName)) / \(String(describing: vuiLa?.normalizedAddressStreet)) / \(String(describing: vuiLa?.roadName)) / \(String(describing: vuiLa?.alleyQuery)) / \(String(describing: vuiLa?.addressCity)))")
    check(ParsedMapLink.normalizedStreet("P. Kim Mã/4 Ngõ 371") == "4/371 Kim Mã",
          "Road-prefixed slash without trailing road appends prefix road")

    let kiot5 = MapLinkParser.parse("https://maps.google.com?q=Kiot+5+Ng.+409+P.+Kim+M%C3%A3,+Gi%E1%BA%A3ng+V%C3%B5,+H%C3%A0+N%E1%BB%99i&ftid=0x3135ab005e748587:0xb811b5931384b560&entry=gps")
    check(kiot5?.businessName == nil
          && kiot5?.normalizedAddressStreet == "5/409 Kim Mã"
          && kiot5?.roadName == "Kim Mã"
          && kiot5?.alleyQuery == "Ngõ 409 Kim Mã"
          && kiot5?.addressWard == "Giảng Võ"
          && kiot5?.addressCity == "Hà Nội",
          "Kiot 5 alley address parses cleanly (got \(String(describing: kiot5?.businessName)) / \(String(describing: kiot5?.normalizedAddressStreet)) / \(String(describing: kiot5?.roadName)) / \(String(describing: kiot5?.alleyQuery)))")

    let banhCuon = MapLinkParser.parse("https://maps.google.com?q=B%C3%A1nh+cu%E1%BB%91n+gia+truy%E1%BB%81n,+120-A6+P.+Tr%E1%BA%A7n+Huy+Li%E1%BB%87u,+Khu+t%E1%BA%ADp+th%E1%BB%83+Gi%E1%BA%A3ng+V%C3%B5,+Gi%E1%BA%A3ng+V%C3%B5,+H%C3%A0+N%E1%BB%99i&ftid=0x3135abb57726bdb9:0xc3a76ac855f1823b&entry=gps")
    check(banhCuon?.businessName == "Bánh cuốn gia truyền"
          && banhCuon?.displayAddress == "120-A6 P. Trần Huy Liệu, Khu tập thể Giảng Võ, Giảng Võ, Hà Nội"
          && banhCuon?.normalizedAddressStreet == "120-A6 Trần Huy Liệu"
          && banhCuon?.roadName == "Trần Huy Liệu"
          && banhCuon?.addressWard == "Giảng Võ"
          && banhCuon?.addressCity == "Hà Nội",
          "Bánh cuốn gia truyền hyphenated block house number splits cleanly (got \(String(describing: banhCuon?.businessName)) / \(String(describing: banhCuon?.normalizedAddressStreet)) / \(String(describing: banhCuon?.roadName)))")
    check(LinkLookup.houseNumber(in: "7-Eleven Coffee") == nil,
          "7-Eleven is not treated as a hyphenated house number")
    check(LinkLookup.pick(from: [OpenMapServices.Place(name: "Bánh cuốn", detail: "120 A6 Tran Huy Lieu, Giang Vo", coordinate: pin)],
                          near: nil, houseNumber: "120-A6", road: "Trần Huy Liệu") != nil,
          "120-A6 matches space-separated '120 A6 Tran Huy Lieu'")

    let theBistro = MapLinkParser.parse("https://maps.google.com?q=2+The+Bistro,+2C+P.+Kim+M%C3%A3,+Khu+Ngo%E1%BA%A1i+Giao+%C4%90o%C3%A0n+V%E1%BA%A1n+Ph%C3%BAc,+Ng%E1%BB%8Dc+H%C3%A0,+H%C3%A0+N%E1%BB%99i&ftid=0x3135ab6d7f522195:0x1c56375df7ed0f8b&entry=gps")
    check(theBistro?.businessName == "2 The Bistro"
          && theBistro?.normalizedAddressStreet == "2C Kim Mã"
          && theBistro?.roadName == "Kim Mã"
          && theBistro?.addressWard == "Ngọc Hà"
          && theBistro?.addressCity == "Hà Nội",
          "Numbered business name '2 The Bistro' splits from '2C P. Kim Mã' (got \(String(describing: theBistro?.businessName)) / \(String(describing: theBistro?.normalizedAddressStreet)) / \(String(describing: theBistro?.roadName)))")
    check(MapLinkParser.parse("Ngách 3, Ngõ 84 P. Ngọc Khánh, Hà Nội\nhttps://maps.app.goo.gl/z")?.businessName == nil,
          "Bare alley before comma is not mistaken for a business name")

    let sorryWrapped = MapLinkParser.parse("https://www.google.com/sorry/index?continue=https%3A%2F%2Fmaps.google.com%3Fq%3DAn%2BKhang%2BBeef%2BRestaurant%2C%2B102%2BP.%2BV%25C5%25A9%2BPh%25E1%25BA%25A1m%2BH%25C3%25A0m%2C%2BY%25C3%25AAn%2BH%25C3%25B2a%2C%2BH%25C3%25A0%2BN%25E1%25BB%2599i%2B10000")
    check(sorryWrapped?.businessName == "An Khang Beef Restaurant"
          && sorryWrapped?.normalizedAddressStreet == "102 Vũ Phạm Hàm"
          && sorryWrapped?.roadName == "Vũ Phạm Hàm"
          && sorryWrapped?.addressWard == "Yên Hòa"
          && sorryWrapped?.addressCity == "Hà Nội"
          && sorryWrapped?.resolvedURL != nil,
          "Google /sorry/index?continue= unwraps cleanly and preserves resolvedURL (got \(String(describing: sorryWrapped?.businessName)) / \(String(describing: sorryWrapped?.normalizedAddressStreet)))")

    let himc = MapLinkParser.parse("https://maps.google.com?q=C%C6%A1m+S%C6%B0%E1%BB%9Dn+Cay+HiMC+-+%C4%90%C3%AA+La+Th%C3%A0nh,+23+Ng%C3%B5+371+%C4%90%C3%AA+La+Th%C3%A0nh,+%C3%94+Ch%E1%BB%A3+D%E1%BB%ABa,+H%C3%A0+N%E1%BB%99i")
    check(himc?.businessName == "Cơm Sườn Cay HiMC - Đê La Thành"
          && himc?.shortBusinessName == "Cơm Sườn Cay HiMC"
          && himc?.normalizedAddressStreet == "23/371 Đê La Thành"
          && himc?.roadName == "Đê La Thành"
          && himc?.alleyQuery == "Ngõ 371 Đê La Thành",
          "Cơm Sườn Cay HiMC parses cleanly")

    let thirtyDays = MapLinkParser.parse("https://maps.google.com?q=30Days+Cafe+-+L%C3%A1ng+H%E1%BA%A1,+19+Ng.+10+P.+L%C3%A1ng+H%E1%BA%A1,+Ba+%C4%90%C3%ACnh,+H%C3%A0+N%E1%BB%99i")
    check(thirtyDays?.businessName == "30Days Cafe - Láng Hạ"
          && thirtyDays?.shortBusinessName == "30Days Cafe"
          && thirtyDays?.normalizedAddressStreet == "19/10 Láng Hạ"
          && thirtyDays?.roadName == "Láng Hạ",
          "30Days Cafe parses cleanly")

    check(near(MapLinkParser.extractZoomedCoordinate(fromWebText: "https://www.google.com/maps/place/Test/@21.0285,105.8542,17z"), 21.0285, 105.8542),
          "extractZoomedCoordinate accepts zoomed-in @lat,lon,17z")
    check(near(MapLinkParser.extractZoomedCoordinate(fromWebText: "https://www.google.com/maps/place/Test/data=!3d21.0285!4d105.8542"), 21.0285, 105.8542),
          "extractZoomedCoordinate accepts exact !3d!4d pin")
    check(MapLinkParser.extractZoomedCoordinate(fromWebText: "https://www.google.com/maps/@15.9,105.8,5z") == nil,
          "extractZoomedCoordinate ignores low-zoom country viewport")
    check(MapLinkParser.extractZoomedCoordinate(fromWebText: "https://www.google.com/maps/@37.0625,-95.677068,17z") == nil,
          "extractZoomedCoordinate ignores dummy US-center coordinate")

    let miChan = MapLinkParser.parse("https://maps.google.com?q=M%C3%AC+Ch%E1%BA%A1n,+107+C4,+Khu+t%E1%BA%ADp+th%E1%BB%83+B%E1%BA%AFc+Th%C3%A0nh+C%C3%B4ng,+Gi%E1%BA%A3ng+V%C3%B5,+H%C3%A0+N%E1%BB%99i+10000&ftid=0x3135ab0052cfe7bb:0xf593058ae722dadd&entry=gps")
    check(miChan?.businessName == "Mì Chạn"
          && miChan?.displayAddress == "107 C4, Khu tập thể Bắc Thành Công, Giảng Võ, Hà Nội 10000"
          && miChan?.normalizedAddressStreet == "Khu tập thể Bắc Thành Công"
          && miChan?.roadName == nil
          && miChan?.addressWard == "Giảng Võ"
          && miChan?.addressCity == "Hà Nội",
          "Mì Chạn skips block code '107 C4' and uses complex name (got \(String(describing: miChan?.businessName)) / \(String(describing: miChan?.normalizedAddressStreet)) / \(String(describing: miChan?.roadName)))")

    let floorPrefix = MapLinkParser.parse("Tầng 2, 15 P. Lý Thường Kiệt, Hoàn Kiếm, Hà Nội\nhttps://maps.app.goo.gl/t2")
    check(floorPrefix?.normalizedAddressStreet == "15 Lý Thường Kiệt"
          && floorPrefix?.roadName == "Lý Thường Kiệt",
          "Floor prefix 'Tầng 2' advances to real street (got \(String(describing: floorPrefix?.normalizedAddressStreet)) / \(String(describing: floorPrefix?.roadName)))")

    let blockOnly = MapLinkParser.parse("Mì Chạn, 107 C4, Giảng Võ, Hà Nội\nhttps://maps.app.goo.gl/c4")
    check(blockOnly?.normalizedAddressStreet == nil && blockOnly?.roadName == nil,
          "Block code without housing complex yields nil street/road (got \(String(describing: blockOnly?.normalizedAddressStreet)) / \(String(describing: blockOnly?.roadName)))")

    check(MapLinkParser.extractZoomedCoordinate(fromWebText: "https://www.google.com/maps/@0,0,17z") == nil,
          "extractZoomedCoordinate rejects Null Island @0,0,17z")
    check(MapLinkParser.extractZoomedCoordinate(fromWebText: "data=!3d0.0!4d0.0") == nil,
          "extractZoomedCoordinate rejects Null Island !3d0.0!4d0.0")
    check(near(MapLinkParser.extractZoomedCoordinate(fromWebText: "data=!3d21.0285!4d105.8542!3d0.0!4d0.0"), 21.0285, 105.8542),
          "Trailing Null Island does not overwrite real !3d!4d pin")
    check(MapLinkParser.parse("https://www.google.com/maps/@0.0,0.0,17z") == nil,
          "parse rejects viewport-only Null Island")
    check(MapLinkParser.parse("0.0, 0.0") == nil,
          "parse rejects raw Null Island coordinates")
    check(MapLinkParser.isPlaceholderCoordinate(lat: 0, lon: 0),
          "isPlaceholderCoordinate identifies (0, 0)")

    let googleMapsPlaceholder = MapLinkParser.parse("Google Maps\nhttps://maps.app.goo.gl/abc")
    check(googleMapsPlaceholder?.shortURL?.absoluteString == "https://maps.app.goo.gl/abc"
          && googleMapsPlaceholder?.label == nil
          && googleMapsPlaceholder?.businessName == nil
          && googleMapsPlaceholder?.textLines.isEmpty == true,
          "Placeholder 'Google Maps' line is stripped from shared short link")
    let loadingPlaceholder = MapLinkParser.parse("Loading...\nhttps://maps.app.goo.gl/abc")
    check(loadingPlaceholder?.label == nil
          && loadingPlaceholder?.businessName == nil
          && loadingPlaceholder?.textLines.isEmpty == true,
          "Placeholder 'Loading...' line is stripped from shared short link")
    check(MapLinkParser.parse("https://maps.google.com/?q=Google+Maps") == nil,
          "Google Maps ?q=Google+Maps placeholder is ignored")
    let droppedPin = MapLinkParser.parse("https://maps.google.com/?q=Dropped+Pin&ll=21.0285,105.8542")
    check(near(droppedPin?.coordinate, 21.0285, 105.8542) && droppedPin?.label == nil,
          "Dropped Pin preserves exact pin while dropping placeholder label")
    let ftidOnly = MapLinkParser.parse("https://maps.google.com/?ftid=0x3135ab0052cfe7bb:0xf593058ae722dadd")
    check(ftidOnly != nil && ftidOnly?.coordinate == nil && ftidOnly?.label == nil && ftidOnly?.resolvedURL != nil,
          "ftid-only Google Maps URL is accepted for WebMapResolver")
    let cidOnly = MapLinkParser.parse("https://maps.google.com/?cid=1234567890")
    check(cidOnly != nil && cidOnly?.resolvedURL != nil,
          "cid-only Google Maps URL is accepted for WebMapResolver")
    check(MapLinkParser.parse("https://maps.google.com/?entry=gps") == nil,
          "Bare Google Maps ?entry=gps URL without coords/label/id is rejected")

    let gmQLabel = MapLinkParser.parse("https://maps.google.com/?q=21.0285,105.8542(Ho+Hoan+Kiem)")
    check(near(gmQLabel?.coordinate, 21.0285, 105.8542) && gmQLabel?.isExactPin == true && gmQLabel?.label == "Ho Hoan Kiem",
          "Google ?q=lat,lon(Label) extracts exact pin and label")

    let gmQLoc = MapLinkParser.parse("https://maps.google.com/maps?q=loc:21.0285,105.8542")
    check(near(gmQLoc?.coordinate, 21.0285, 105.8542) && gmQLoc?.isExactPin == true,
          "Google ?q=loc:lat,lon extracts exact pin")

    let gmDest = MapLinkParser.parse("https://www.google.com/maps/dir/?api=1&destination=21.0285,105.8542")
    check(near(gmDest?.coordinate, 21.0285, 105.8542) && gmDest?.isExactPin == true,
          "Google ?api=1&destination=lat,lon extracts exact pin")

    let gmViewport = MapLinkParser.parse("https://www.google.com/maps/@21.0285,105.8542,16z")
    check(near(gmViewport?.coordinate, 21.0285, 105.8542) && gmViewport?.isExactPin == false,
          "Google viewport-only @lat,lon sets isExactPin == false")

    let gmNameOnly = MapLinkParser.parse("https://www.google.com/maps/place/Lotte+Center+Hanoi/")
    check(gmNameOnly?.coordinate == nil && gmNameOnly?.label == "Lotte Center Hanoi",
          "Google name-only /place/ extracts label without coordinates")

    let gmShort = MapLinkParser.parse("Phở Thìn\nhttps://maps.app.goo.gl/abc123")
    check(gmShort?.shortURL?.absoluteString == "https://maps.app.goo.gl/abc123" && gmShort?.label == "Phở Thìn",
          "Short maps.app.goo.gl link with surrounding share text preserves shortURL and label")

    let gooShort = MapLinkParser.parse("https://goo.gl/maps/xyz789")
    check(gooShort?.shortURL?.absoluteString == "https://goo.gl/maps/xyz789",
          "Short goo.gl/maps link detected as shortURL")

    let consent = MapLinkParser.parse(
        "https://consent.google.com/m?continue=https%3A%2F%2Fwww.google.com%2Fmaps%2F%3Fq%3D21.0285%2C105.8542"
    )
    check(near(consent?.coordinate, 21.0285, 105.8542) && consent?.isExactPin == true,
          "Google consent.google.com redirect unwraps cleanly")

    let appleLL = MapLinkParser.parse("https://maps.apple.com/?ll=21.0285,105.8542&q=Hanoi+Opera+House")
    check(near(appleLL?.coordinate, 21.0285, 105.8542) && appleLL?.isExactPin == true && appleLL?.label == "Hanoi Opera House",
          "Apple Maps ?ll=&q= extracts exact pin and label")

    let applePlace = MapLinkParser.parse("https://maps.apple.com/place?coordinate=21.0322,105.8126&name=Lotte+Center")
    check(near(applePlace?.coordinate, 21.0322, 105.8126) && applePlace?.isExactPin == true && applePlace?.label == "Lotte Center",
          "Apple Maps /place?coordinate=&name= extracts exact pin and label")

    let osmPin = MapLinkParser.parse("https://www.openstreetmap.org/?mlat=21.0285&mlon=105.8542#map=17/21.0300/105.8500")
    check(near(osmPin?.coordinate, 21.0285, 105.8542) && osmPin?.isExactPin == true,
          "OSM mlat/mlon preferred over #map= viewport")

    let osmMap = MapLinkParser.parse("https://www.openstreetmap.org/#map=16/21.0300/105.8500")
    check(near(osmMap?.coordinate, 21.0300, 105.8500) && osmMap?.isExactPin == false,
          "OSM #map= fallback sets isExactPin == false")

    let geoURI = MapLinkParser.parse("geo:21.0285,105.8542?q=21.0285,105.8542(Hanoi+Station)")
    check(near(geoURI?.coordinate, 21.0285, 105.8542) && geoURI?.isExactPin == true && geoURI?.label == "Hanoi Station",
          "geo: URI extracts exact pin and label")

    let rawCoord = MapLinkParser.parse("21.0285, 105.8542")
    check(near(rawCoord?.coordinate, 21.0285, 105.8542) && rawCoord?.isExactPin == true,
          "Raw decimal coordinates parse as exact pin")
    check(MapLinkParser.parse("54 Liễu Giai") == nil, "House-number address rejected by MapLinkParser")
    check(MapLinkParser.parse("12, 34") == nil, "Integer pair without decimal rejected by MapLinkParser")
    check(MapLinkParser.parse("99.5, 200.1") == nil, "Out-of-range coordinates rejected by MapLinkParser")
    check(MapLinkParser.parse("https://example.com/article") == nil, "Unrecognized web URL rejected by MapLinkParser")

    let openAction = MapLinkParser.parseAppURL(
        URL(string: "pebbleopennav://open?url=https%3A%2F%2Fmaps.app.goo.gl%2Fabc123")!
    )
    check(openAction == .openLink("https://maps.app.goo.gl/abc123", startImmediately: false),
          "pebbleopennav://open parses link with startImmediately == false")
    let routeAction = MapLinkParser.parseAppURL(
        URL(string: "pebbleopennav://route?lat=21.0285&lon=105.8542&name=Home&go=1")!
    )
    check(routeAction == .routeCoordinate(Coordinate(lat: 21.0285, lon: 105.8542), name: "Home", startImmediately: true),
          "pebbleopennav://route parses coordinate, name, and go=1")
    check(MapLinkParser.parseAppURL(URL(string: "pebbleopennav://stop")!) == .stopNavigation,
          "pebbleopennav://stop parses as stopNavigation")

    // 9. RoadWarnings (g-navigation compatible): gzip, GeoJSON/CSV, dedupe, 30 m lateral, motorbike cap, camera speedKmh fallback.
    let gzBytes: [UInt8] = [
        31, 139, 8, 0, 0, 0, 0, 0, 2, 3, 125, 142, 193, 10, 130, 64, 16, 134, 223, 101, 206, 42, 171, 36,
        212, 94, 213, 131, 164, 24, 229, 37, 66, 98, 201, 97, 93, 82, 139, 93, 219, 131, 226, 187, 55, 25,
        68, 135, 232, 54, 255, 204, 247, 127, 204, 4, 22, 181, 81, 183, 30, 184, 239, 128, 70, 171, 222, 1,
        6, 52, 131, 43, 71, 112, 224, 34, 58, 212, 194, 0, 63, 77, 160, 106, 58, 201, 209, 245, 105, 223,
        138, 1, 120, 224, 123, 140, 198, 165, 207, 66, 111, 205, 66, 7, 174, 170, 127, 97, 66, 17, 212,
        160, 168, 85, 47, 99, 148, 26, 145, 28, 27, 162, 205, 29, 177, 222, 118, 13, 240, 144, 205, 21,
        101, 37, 251, 47, 189, 249, 99, 15, 62, 246, 195, 46, 73, 226, 115, 150, 230, 105, 73, 180, 21,
        237, 3, 23, 229, 138, 10, 22, 27, 117, 105, 145, 168, 188, 40, 139, 125, 116, 140, 178, 228, 231,
        47, 115, 53, 63, 1, 181, 217, 168, 217, 1, 1, 0, 0,
    ]
    let gzDataset = try? WarningDataset.parse(data: Data(gzBytes))
    check(gzDataset?.revision == "test-gz"
          && gzDataset?.cameras.count == 1
          && gzDataset?.cameras[0].kind == .ai
          && gzDataset?.cameras[0].speedKmh == 50
          && gzDataset?.signs.count == 1
          && gzDataset?.signs[0].kind == .speedLimit
          && gzDataset?.signs[0].valueKmh == 40
          && gzDataset?.signs[0].vehicle == .motorcycle,
          "WarningDataset.parse decompresses real RFC 1952 .json.gz pack (got \(String(describing: gzDataset)))")

    let geoJSON = Data(#"""
    {"type":"FeatureCollection","features":[
      {"type":"Feature","geometry":{"type":"Point","coordinates":[105.805,21.0]},"properties":{"kind":"red_light","heading":90,"speed_kmh":50}},
      {"type":"Feature","geometry":{"type":"Point","coordinates":[999,21.0]},"properties":{"kind":"speed"}}
    ]}
    """#.utf8)
    let geoParsed = try? WarningDataset.parse(data: geoJSON)
    check(geoParsed?.cameras.count == 1 && geoParsed?.cameras[0].kind == .redLight && geoParsed?.cameras[0].speedKmh == 50,
          "WarningDataset.parse reads GeoJSON FeatureCollection and skips malformed rows")

    let csvData = Data("# comment\nlat,lon,kind,dir_deg,speed_kmh\n21.0,105.805,speed,90,60\nbad,row\n".utf8)
    let csvParsed = try? WarningDataset.parse(data: csvData)
    check(csvParsed?.cameras.count == 1 && csvParsed?.cameras[0].kind == .speed && csvParsed?.cameras[0].speedKmh == 60,
          "WarningDataset.parse reads CSV camera rows and skips header/malformed rows")

    let resolveRoute = Route(shape: [Coordinate(lat: 21.0, lon: 105.80), Coordinate(lat: 21.0, lon: 105.82)],
                             maneuvers: [
                                 ValhallaManeuver(type: 1, instruction: "Start", verbalTransitionAlertInstruction: nil, streetNames: nil, beginStreetNames: nil, roundaboutExitCount: nil, beginShapeIndex: 0, endShapeIndex: 0, length: 0, time: 0),
                                 ValhallaManeuver(type: 4, instruction: "Arrive", verbalTransitionAlertInstruction: nil, streetNames: nil, beginStreetNames: nil, roundaboutExitCount: nil, beginShapeIndex: 1, endShapeIndex: 1, length: 2, time: 180),
                             ], totalTime: 180)
    let resolveDS = WarningDataset(
        revision: "r1",
        source: "test",
        cameras: [
            // Duplicate speed camera near the CAMERA sign below (should win because personal + speedKmh).
            CameraPin(id: "personal:1", lat: 21.0, lon: 105.8051, kind: .speed, dirDeg: 90, source: "personal", speedKmh: 50),
            // Parallel frontage road camera ~40 m north (must be rejected by 30 m limit).
            CameraPin(id: "frontage:1", lat: 21.00036, lon: 105.808, kind: .speed, dirDeg: 90, source: "osm"),
        ],
        signs: [
            RoadSign(id: "cam-sign", lat: 21.0, lon: 105.8050, kind: .camera, valueKmh: 50, cameraKind: .speed, vehicle: .all, dirDeg: 90),
            RoadSign(id: "lim-moto", lat: 21.0, lon: 105.8020, kind: .speedLimit, valueKmh: 40, vehicle: .motorcycle, dirDeg: 90),
            RoadSign(id: "lim-car", lat: 21.0, lon: 105.8025, kind: .speedLimit, valueKmh: 80, vehicle: .car, dirDeg: 90),
            RoadSign(id: "lim-end", lat: 21.0, lon: 105.8100, kind: .speedLimitEnd, vehicle: .all, dirDeg: 90),
        ]
    )
    let motoResolved = WarningResolver.resolve(dataset: resolveDS, on: resolveRoute, costing: .motorbike)
    check(motoResolved.cameras.count == 1 && motoResolved.cameras[0].pin.id == "personal:1",
          "WarningResolver dedupes CAMERA sign + personal pin and drops 40 m frontage-road pin (got \(motoResolved.cameras.map(\.pin.id)))")
    check(motoResolved.supplementalLimits.count == 1 && motoResolved.supplementalLimits[0].limitKmh == 40,
          "WarningResolver derives motorcycle SPEED_LIMIT span bounded by SPEED_LIMIT_END (got \(motoResolved.supplementalLimits))")

    let carResolved = WarningResolver.resolve(dataset: resolveDS, on: resolveRoute, costing: .car)
    check(carResolved.supplementalLimits.count == 1 && carResolved.supplementalLimits[0].limitKmh == 80,
          "WarningResolver applies CAR vehicle scope filter")

    let baseSpans = [
        SpeedLimitSegment(startM: 0, endM: 1000, limitKmh: 80),
        SpeedLimitSegment(startM: 1000, endM: 2000, limitKmh: 90),
        SpeedLimitSegment(startM: 2000, endM: 3000, limitKmh: 50),
    ]
    let motoCapped = WarningResolver.effectiveSpeedLimits(base: baseSpans, supplemental: [], costing: .motorbike)
    check(motoCapped.speedLimit(atAlongM: 500) == 60
          && motoCapped.speedLimit(atAlongM: 1500) == 70
          && motoCapped.speedLimit(atAlongM: 2500) == 50,
          "Vietnam motorbike speed cap maps 80->60, 90->70, 50->50")
    let carUncapped = WarningResolver.effectiveSpeedLimits(base: baseSpans, supplemental: [], costing: .car)
    check(carUncapped.speedLimit(atAlongM: 500) == 80, "Car costing keeps 80 km/h uncapped")

    check(CameraAlert.alertDistanceM(speedKmh: 30, kind: .speed) == 250
          && CameraAlert.alertDistanceM(speedKmh: 120, kind: .speed) == 600,
          "Speed cameras use longer 250...600 m lead window")

    // Guidance falls back to approaching camera's speedKmh when route.speedLimits is empty.
    var camSpeedRoute = resolveRoute
    camSpeedRoute.cameraPins = [CameraPin(id: "cam:50", lat: 21.0, lon: 105.802, kind: .speed, dirDeg: 90, source: "test", speedKmh: 50)]
    let camGuidance = Guidance(route: camSpeedRoute)
    let camUpdate = camGuidance.update(Coordinate(lat: 21.0, lon: 105.8002), accuracy: 5, course: 90, speed: 60 / 3.6, time: at(200))
    check(camUpdate?.alertKind == 1 && camUpdate?.speedLimitKmh == 50,
          "Guidance falls back to approaching camera speedKmh (got alert=\(camUpdate?.alertKind ?? -1), limit=\(camUpdate?.speedLimitKmh ?? -1))")

    // 10. Motorbike-first routing options, backup route selection, and BackupRouteMatcher.
    let motoReq = OpenMapServices.routeRequest(
        from: Coordinate(lat: 21.0, lon: 105.80), to: Coordinate(lat: 21.0, lon: 105.82),
        costing: .motorbike, language: "en-US", heading: nil
    )
    let motoScooterOpts = (motoReq["costing_options"] as? [String: Any])?["motor_scooter"] as? [String: Any]
    check((motoScooterOpts?["use_primary"] as? Double) == 0.7
          && (motoScooterOpts?["maneuver_penalty"] as? Double) == 12.0
          && (motoScooterOpts?["alley_factor"] as? Double) == 4.0
          && (motoScooterOpts?["service_penalty"] as? Double) == 30.0,
          "routeRequest sets tuned motor_scooter costing_options for .motorbike (got \(String(describing: motoScooterOpts)))")
    let carReq = OpenMapServices.routeRequest(
        from: Coordinate(lat: 21.0, lon: 105.80), to: Coordinate(lat: 21.0, lon: 105.82),
        costing: .car, language: "en-US", heading: nil
    )
    check(carReq["costing_options"] == nil, "routeRequest omits costing_options for .car")

    let baseManeuvers = [
        ValhallaManeuver(type: 1, instruction: "Start", verbalTransitionAlertInstruction: nil, streetNames: nil, beginStreetNames: nil, roundaboutExitCount: nil, beginShapeIndex: 0, endShapeIndex: 0, length: 0, time: 0),
        ValhallaManeuver(type: 4, instruction: "Arrive", verbalTransitionAlertInstruction: nil, streetNames: nil, beginStreetNames: nil, roundaboutExitCount: nil, beginShapeIndex: 1, endShapeIndex: 1, length: 2, time: 180),
    ]
    let primaryCandidate = Route(shape: [Coordinate(lat: 21.0000, lon: 105.800), Coordinate(lat: 21.0000, lon: 105.820)],
                                 maneuvers: baseManeuvers, totalTime: 180)
    let duplicateCandidate = Route(shape: [Coordinate(lat: 21.00005, lon: 105.800), Coordinate(lat: 21.00005, lon: 105.820)],
                                   maneuvers: baseManeuvers, totalTime: 182)
    let parallelBackup = Route(shape: [Coordinate(lat: 21.00054, lon: 105.800), Coordinate(lat: 21.00054, lon: 105.820)],
                               maneuvers: [
                                   ValhallaManeuver(type: 1, instruction: "Start north", verbalTransitionAlertInstruction: nil, streetNames: nil, beginStreetNames: nil, roundaboutExitCount: nil, beginShapeIndex: 0, endShapeIndex: 0, length: 0, time: 0),
                                   ValhallaManeuver(type: 4, instruction: "Arrive", verbalTransitionAlertInstruction: nil, streetNames: nil, beginStreetNames: nil, roundaboutExitCount: nil, beginShapeIndex: 1, endShapeIndex: 1, length: 2, time: 200),
                               ], totalTime: 200)
    let selected = OpenMapServices.selectRouteWithBackups(primaryCandidate, among: [duplicateCandidate, parallelBackup])
    check(selected.backups.count == 1 && abs(selected.backups[0].totalTime - 200) < 0.01,
          "selectRouteWithBackups keeps distinct valid alternate and deduplicates identical path (got \(selected.backups.count))")

    let bannedPrimary = Route(shape: primaryCandidate.shape, maneuvers: baseManeuvers, totalTime: 250)
    let bannedAlt = Route(shape: parallelBackup.shape, maneuvers: parallelBackup.maneuvers, totalTime: 180)
    let rushGuarded = OpenMapServices.selectRouteWithBackups(bannedPrimary, among: [bannedAlt])
    check(rushGuarded.backups.isEmpty && abs(rushGuarded.primary.totalTime - 250) < 0.01,
          "selectRouteWithBackups drops backups when rush-hour guard triggers")

    let matcher = BackupRouteMatcher()
    matcher.setBackups([parallelBackup], clearCooldown: true)
    let onBackup = Coordinate(lat: 21.00054, lon: 105.810)
    check(matcher.evaluate(location: onBackup, accuracy: 5, course: 90, speed: 6, primaryDistance: 60, onPrimary: true, time: at(10)) == nil
          && !matcher.isConfirming,
          "BackupRouteMatcher ignores backup while on primary")
    check(matcher.evaluate(location: onBackup, accuracy: 5, course: 90, speed: 0.5, primaryDistance: 60, onPrimary: false, time: at(11)) == nil
          && !matcher.isConfirming,
          "BackupRouteMatcher ignores stationary fixes")
    check(matcher.evaluate(location: onBackup, accuracy: 5, course: 0, speed: 6, primaryDistance: 60, onPrimary: false, time: at(12)) == nil
          && !matcher.isConfirming,
          "BackupRouteMatcher ignores perpendicular crossing")
    check(matcher.evaluate(location: onBackup, accuracy: 5, course: 90, speed: 6, primaryDistance: 60, onPrimary: false, time: at(13)) == nil
          && matcher.isConfirming,
          "BackupRouteMatcher fix 1 starts confirmation without switching")
    check(matcher.evaluate(location: onBackup, accuracy: 5, course: 90, speed: 6, primaryDistance: 60, onPrimary: false, time: at(14)) == nil
          && matcher.isConfirming,
          "BackupRouteMatcher fix 2 continues confirmation without switching")
    let snapped = matcher.evaluate(location: onBackup, accuracy: 5, course: 90, speed: 6, primaryDistance: 60, onPrimary: false, time: at(15))
    check(snapped != nil && !matcher.isConfirming,
          "BackupRouteMatcher fix 3 snaps to backup route and clears confirming state")

    let parallelBackup2 = Route(shape: [Coordinate(lat: 21.00108, lon: 105.800), Coordinate(lat: 21.00108, lon: 105.820)],
                                maneuvers: parallelBackup.maneuvers, totalTime: 210)
    matcher.setBackups([parallelBackup2], clearCooldown: false)
    let onBackup2 = Coordinate(lat: 21.00108, lon: 105.810)
    check(matcher.evaluate(location: onBackup2, accuracy: 5, course: 90, speed: 6, primaryDistance: 120, onPrimary: false, time: at(18)) == nil
          && matcher.evaluate(location: onBackup2, accuracy: 5, course: 90, speed: 6, primaryDistance: 120, onPrimary: false, time: at(19)) == nil
          && matcher.evaluate(location: onBackup2, accuracy: 5, course: 90, speed: 6, primaryDistance: 120, onPrimary: false, time: at(20)) == nil,
          "BackupRouteMatcher enforces 20s post-switch cooldown")
    check(matcher.evaluate(location: onBackup2, accuracy: 5, course: 90, speed: 6, primaryDistance: 120, onPrimary: false, time: at(36)) == nil
          && matcher.evaluate(location: onBackup2, accuracy: 5, course: 90, speed: 6, primaryDistance: 120, onPrimary: false, time: at(37)) == nil
          && matcher.evaluate(location: onBackup2, accuracy: 5, course: 90, speed: 6, primaryDistance: 120, onPrimary: false, time: at(38)) != nil,
          "BackupRouteMatcher switches normally after cooldown expires")

    // 11. Streetless/unnumbered anchor verification (Hanhud Cổ Nhuế 1 link).
    let hanhud = MapLinkParser.parse("https://maps.google.com?q=Hanhud+C%E1%BB%95+Nhu%E1%BA%BF+1,+Ngh%C4%A9a+%C4%90%C3%B4,+H%C3%A0+N%E1%BB%99i&ftid=0x3135ab9f9b82d19b:0x5fe278d533f15330&entry=gps")
    check(hanhud?.displayName == "Hanhud Cổ Nhuế 1"
          && hanhud?.normalizedAddressStreet == "Hanhud Cổ Nhuế 1"
          && hanhud?.roadName == nil
          && hanhud?.addressWard == "Nghĩa Đô"
          && hanhud?.addressCity == "Hà Nội"
          && hanhud?.resolvedURL != nil,
          "Hanhud Cổ Nhuế 1 link parses cleanly (got \(String(describing: hanhud?.displayName)) / \(String(describing: hanhud?.normalizedAddressStreet)) / \(String(describing: hanhud?.roadName)) / \(String(describing: hanhud?.addressWard)) / \(String(describing: hanhud?.addressCity)))")
    let genericFallbacks = [
        OpenMapServices.Place(name: "Cổ Nhuế 1", detail: "Bắc Từ Liêm, Hà Nội", coordinate: pin),
        OpenMapServices.Place(name: "Hà Nội", detail: "Việt Nam", coordinate: pin),
        OpenMapServices.Place(name: "Nghĩa Đô", detail: "Cầu Giấy, Hà Nội", coordinate: pin),
    ]
    check(LinkLookup.pickNamedAnchor(from: genericFallbacks, query: "Hanhud Cổ Nhuế 1", near: nil, ward: "Nghĩa Đô") == nil,
          "pickNamedAnchor rejects generic ward/city fallbacks for Hanhud Cổ Nhuế 1")
    let hanhudBTL = OpenMapServices.Place(name: "Chung cư Hanhud Cổ Nhuế 1", detail: "Bắc Từ Liêm, Hà Nội", coordinate: pin)
    let hanhudND = OpenMapServices.Place(name: "Chung cư Hanhud Cổ Nhuế 1", detail: "Nghĩa Đô, Hà Nội", coordinate: pin)
    check(LinkLookup.pickNamedAnchor(from: [hanhudBTL], query: "Hanhud Cổ Nhuế 1", near: nil, ward: "Nghĩa Đô")?.detail == "Bắc Từ Liêm, Hà Nội",
          "pickNamedAnchor accepts Chung cư Hanhud Cổ Nhuế 1 even when ward differs")
    check(LinkLookup.pickNamedAnchor(from: [hanhudBTL, hanhudND], query: "Hanhud Cổ Nhuế 1", near: nil, ward: "Nghĩa Đô")?.detail == "Nghĩa Đô, Hà Nội",
          "pickNamedAnchor prefers matching ward when multiple hits match")
    let bacThanhCong = OpenMapServices.Place(name: "Tập thể Bắc Thành Công", detail: "Giảng Võ, Hà Nội", coordinate: pin)
    let thanhCong = OpenMapServices.Place(name: "Thành Công", detail: "Ba Đình, Hà Nội", coordinate: pin)
    check(LinkLookup.pickNamedAnchor(from: [thanhCong, bacThanhCong], query: "Khu tập thể Bắc Thành Công", near: nil, ward: "Giảng Võ")?.name == "Tập thể Bắc Thành Công",
          "pickNamedAnchor accepts Tập thể Bắc Thành Công and rejects bare Thành Công")
    let giangVoHit = OpenMapServices.Place(name: "Giang Vo Street", detail: "Ba Dinh, Hanoi", coordinate: pin)
    check(LinkLookup.pickNamedAnchor(from: [giangVoHit], query: "Phố Giảng Võ", near: nil) != nil,
          "pickNamedAnchor matches Phố Giảng Võ against Giang Vo Street")
    let bunBoHue = OpenMapServices.Place(name: "Bún Bò Huế", detail: "Đống Đa, Hà Nội", coordinate: pin)
    check(LinkLookup.pickNamedAnchor(from: [bunBoHue], query: "Phố Huế", near: nil) == nil,
          "pickNamedAnchor rejects Bún Bò Huế for Phố Huế")

    // 12. Lightweight /maps/embed URL builder and HTML JSON parser.
    let ftidEmbed = MapLinkParser.embedRequest(for: URL(string: "https://maps.google.com?q=Hanhud&ftid=0x3135ab9f9b82d19b:0x5fe278d533f15330")!)
    check(ftidEmbed?.hasPlaceID == true && ftidEmbed?.url.absoluteString.contains("!1s0x3135ab9f9b82d19b:0x5fe278d533f15330") == true,
          "embedRequest builds ftid /maps/embed URL with hasPlaceID == true")
    let dataFtidEmbed = MapLinkParser.embedRequest(for: URL(string: "https://www.google.com/maps/place/Test/data=!4m5!3m4!1s0x3135ab0052cfe7bb:0xf593058ae722dadd!8m2")!)
    check(dataFtidEmbed?.hasPlaceID == true && dataFtidEmbed?.url.absoluteString.contains("!1s0x3135ab0052cfe7bb:0xf593058ae722dadd") == true,
          "embedRequest extracts ftid from /data=!1s... path")
    let cidEmbed = MapLinkParser.embedRequest(for: URL(string: "https://maps.google.com/?cid=6909217635434582832")!)
    check(cidEmbed?.hasPlaceID == true && cidEmbed?.url.absoluteString.contains("!4s6909217635434582832") == true,
          "embedRequest builds cid /maps/embed URL with hasPlaceID == true")
    let queryEmbed = MapLinkParser.embedRequest(for: URL(string: "https://maps.google.com/?q=An+Khang+Beef+Restaurant")!)
    check(queryEmbed?.hasPlaceID == false && queryEmbed?.url.absoluteString.contains("!1z") == true,
          "embedRequest builds base64url query /maps/embed URL with hasPlaceID == false")
    check(MapLinkParser.embedRequest(for: URL(string: "https://maps.app.goo.gl/abc")!) == nil
          && MapLinkParser.embedRequest(for: URL(string: "https://example.com")!) == nil,
          "embedRequest ignores shorteners and non-Google URLs")

    let hanhudEmbedHTML = Data(#"""
    <script>function onEmbedLoad() { initEmbed([null,[[["0x3135ab9f9b82d19b:0x5fe278d533f15330","Hanhud Cổ Nhuế 1, Nghĩa Đô, Hà Nội, Vietnam",[21.0496766,105.78418],"6909217635434582832"],"Hanhud Cổ Nhuế 1",["Nghĩa Đô","Hà Nội","Vietnam"]]]]); }</script>
    """#.utf8)
    let parsedHanhud = MapLinkParser.parseEmbedHTML(hanhudEmbedHTML)
    check(near(parsedHanhud?.coordinate, 21.0496766, 105.78418)
          && parsedHanhud?.name == "Hanhud Cổ Nhuế 1"
          && parsedHanhud?.address == "Nghĩa Đô, Hà Nội, Vietnam"
          && parsedHanhud?.ftid == "0x3135ab9f9b82d19b:0x5fe278d533f15330",
          "parseEmbedHTML extracts exact pin, short name, stripped address, and ftid (got \(String(describing: parsedHanhud)))")

    let sydneyEmbedHTML = Data(#"""
    <script>initEmbed([null,[[["0x6b12ae665e892fdd:0x3133f8d75a1ac251","Sydney Opera House, Bennelong Point, Sydney NSW 2000, Australia",[-33.8567844,151.2152967]],"Sydney Opera House","note ]); inside string"]]]);</script>
    """#.utf8)
    let parsedSydney = MapLinkParser.parseEmbedHTML(sydneyEmbedHTML)
    check(near(parsedSydney?.coordinate, -33.8567844, 151.2152967)
          && parsedSydney?.name == "Sydney Opera House",
          "parseEmbedHTML handles negative coordinates and ]); inside JSON string")

    let categoricalHTML = Data(#"""
    <script>initEmbed([null,["27 Ngõ 289 Giảng Võ, Hà Nội"],[[[3724.2,105.8160473,21.02230975]]]]);</script>
    """#.utf8)
    check(MapLinkParser.parseEmbedHTML(categoricalHTML) == nil,
          "parseEmbedHTML returns nil for categorical search without place record")

    let badOrNullHTML = Data(#"""
    <script>initEmbed([null,[[["0x1:0x2","Bad",[0,0]],"Bad"]]]);</script>
    """#.utf8)
    check(MapLinkParser.parseEmbedHTML(badOrNullHTML) == nil,
          "parseEmbedHTML rejects Null Island [0, 0]")

    let beThuiEmbedHTML = Data(#"""
    <script>initEmbed([null,[[["0x3135ab0000000001:0x0000000000000002","Số 01 Bê thui 19 cs4, N07A kđt Dịch Vọng, Cầu Giấy, Hà Nội, Vietnam",[21.0293,105.7942],"2"],"Bê thui 19 cs4",["Số 01, N07A kđt Dịch Vọng","Cầu Giấy","Hà Nội, Vietnam"]]]]);</script>
    """#.utf8)
    let parsedBeThui = MapLinkParser.parseEmbedHTML(beThuiEmbedHTML)
    check(parsedBeThui?.name == "Bê thui 19 cs4"
          && parsedBeThui?.address == "Số 01, N07A kđt Dịch Vọng, Cầu Giấy, Hà Nội, Vietnam",
          "parseEmbedHTML uses structured addressLines so business name is not duplicated in address (got \(String(describing: parsedBeThui)))")

    let bistroEmbedHTML = Data(#"""
    <script>initEmbed([null,[[["0x3135ab6d7f522195:0x1c56375df7ed0f8b","2 The Bistro, 2C P. Kim Mã, Khu Ngoại Giao Đoàn Vạn Phúc, Ngọc Hà, Hà Nội, Vietnam",[21.030954,105.816635],"2041880357790093195"],"The Bistro",["2, 2C P. Kim Mã","Khu Ngoại Giao Đoàn Vạn Phúc","Ngọc Hà, Hà Nội, Vietnam"]]]]);</script>
    """#.utf8)
    let parsedBistro = MapLinkParser.parseEmbedHTML(bistroEmbedHTML)
    check(parsedBistro?.name == "The Bistro"
          && parsedBistro?.address == "2, 2C P. Kim Mã, Khu Ngoại Giao Đoàn Vạn Phúc, Ngọc Hà, Hà Nội, Vietnam",
          "parseEmbedHTML extracts canonical name and addressLines for 2 The Bistro (got \(String(describing: parsedBistro)))")

    print(failures == 0 ? "alpha-check OK" : "alpha-check FAILED (\(failures))")
    exit(failures == 0 ? 0 : 1)
}

if showRequest {
    // As Core Location reports them: course and its accuracy in degrees, speed in m/s
    let c = courseOption?.split(separator: ",").compactMap { Double($0) } ?? []
    let heading = c.count == 3 ? OpenMapServices.heading(course: c[0], courseAccuracy: c[1], speed: c[2]) : nil
    print(json(OpenMapServices.routeRequest(from: from, to: to, costing: costing, language: language, heading: heading),
               pretty: true))
    exit(0)
}

if let replayFile {
    Task {
        do {
            guard let routeFile else { throw OpenMapServices.ServiceError(message: "--replay needs --route-json") }
            let route = try OpenMapServices.parseRoute(Data(contentsOf: URL(fileURLWithPath: routeFile)))
            try await replay(replayFile, route: route, rerouteTo: coordinate(rerouteOption))
            exit(0)
        } catch {
            print("Error: \(error.localizedDescription)")
            exit(1)
        }
    }
    dispatchMain()
}

let server = StepServer()
server.onStateChange = { state in
    if case .failed(let message) = state { print("Server on 127.0.0.1:\(StepServer.port) failed: \(message)") }
}
let light = themeOption == "auto" ? Sun.isUp(at: Date(), at: from) : themeOption == "light"
let ctx = WatchContext(vietnamese: vietnamese, light: light, automaticTheme: themeOption == "auto")
print("Watch theme: \(light ? "light" : "dark")")
server.publish(WatchStep.idle(ctx))
server.start()

Task {
    do {
        let route: Route
        if let routeFile {
            route = try OpenMapServices.parseRoute(Data(contentsOf: URL(fileURLWithPath: routeFile)))
        } else {
            route = try await OpenMapServices.route(from: from, to: to, costing: costing, language: language)
        }
        print(String(format: "Route: %.0f m, %.0fs, %d maneuvers, %d shape points",
                     route.totalLength, route.totalTime, route.maneuvers.count, route.shape.count))
        let guidance = Guidance(route: route)
        var travelled = 0.0
        while true {
            let fix = position(on: route, at: min(travelled, route.totalLength))
            // The simulated speed stands in for the GPS speed; the fix is taken now.
            guard let u = guidance.update(fix, speed: speed, time: Date()) else { break }
            if u.arrived {
                server.publish(WatchStep.ended(arrived: true, ctx))
                print("Arrived. Serving \"ended\" for 20s.")
                break
            }
            let step = WatchStep.step(u, routeGeneration: 1, ctx)
            server.publish(step)
            let stats = server.pollStats
            print(String(format: "%5.0f m  next in %4.0f m  off-route %4.1f m  %4.0f m / %4.0fs left  polls %d  | %@",
                         travelled, u.distanceToManeuver, u.distanceFromRoute, u.remainingDistance,
                         u.remainingTime, stats.count, step["instruction"] as? String ?? ""))
            travelled += speed
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        try await Task.sleep(nanoseconds: 20_000_000_000)
        let stats = server.pollStats
        print(String(format: "Watch polled %d times, longest gap %.1fs", stats.count, stats.maxGap))
        exit(0)
    } catch {
        print("Error: \(error.localizedDescription)")
        exit(1)
    }
}
dispatchMain()
