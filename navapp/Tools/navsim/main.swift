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
    // Alpha-feature self-check (branch alpha-feature): G Navigation's 64
    // maneuver icon names, speed-limit segment parsing, and alert policy.
    // No network: `navsim --alpha` exits 0 only if every check passes.
    var failures = 0
    func check(_ ok: Bool, _ label: String) {
        print("\(ok ? "ok  " : "FAIL") \(label)")
        if !ok { failures += 1 }
    }
    let gnavNames = """
    depart destination destination_left destination_right destination_straight fork_left fork_right \
    keep_left keep_right merge merge_left merge_right name_change off_ramp_keep_left off_ramp_keep_right \
    off_ramp_normal_left off_ramp_normal_right off_ramp_sharp_left off_ramp_sharp_right \
    off_ramp_slight_left off_ramp_slight_right off_ramp_u_turn_left off_ramp_u_turn_right \
    on_ramp_keep_left on_ramp_keep_right on_ramp_normal_left on_ramp_normal_right on_ramp_sharp_left \
    on_ramp_sharp_right on_ramp_slight_left on_ramp_slight_right on_ramp_u_turn_left on_ramp_u_turn_right \
    roundabout_enter_and_exit_ccw roundabout_enter_and_exit_ccw_normal_left \
    roundabout_enter_and_exit_ccw_normal_right roundabout_enter_and_exit_ccw_sharp_left \
    roundabout_enter_and_exit_ccw_sharp_right roundabout_enter_and_exit_ccw_slight_left \
    roundabout_enter_and_exit_ccw_slight_right roundabout_enter_and_exit_ccw_straight \
    roundabout_enter_and_exit_ccw_u_turn roundabout_enter_and_exit_cw \
    roundabout_enter_and_exit_cw_normal_left roundabout_enter_and_exit_cw_normal_right \
    roundabout_enter_and_exit_cw_sharp_left roundabout_enter_and_exit_cw_sharp_right \
    roundabout_enter_and_exit_cw_slight_left roundabout_enter_and_exit_cw_slight_right \
    roundabout_enter_and_exit_cw_straight roundabout_enter_and_exit_cw_u_turn \
    roundabout_enter_ccw roundabout_enter_cw roundabout_exit_ccw roundabout_exit_cw straight \
    turn_normal_left turn_normal_right turn_sharp_left turn_sharp_right turn_slight_left \
    turn_slight_right u_turn_left u_turn_right
    """.split(separator: " ").map(String.init)
    check(gnavNames.count == 64, "GNav icon list has 64 names (got \(gnavNames.count))")
    let mapped = gnavNames.map { GNavManeuverMap.watchManeuver(gnavIconName: $0) }
    check(mapped.allSatisfy { $0 != .none }, "every GNav name maps to a real watch icon")
    func expect(_ name: String, _ want: WatchManeuver) {
        let got = GNavManeuverMap.watchManeuver(gnavIconName: name)
        check(got == want, "\(name) -> \(got) (want \(want))")
    }
    expect("depart", .straight)
    expect("destination_right", .arrive)
    expect("name_change", .straight)
    expect("turn_sharp_left", .sharpLeft)
    expect("turn_slight_right", .slightRight)
    expect("turn_normal_left", .left)
    expect("u_turn_right", .uturnRight)
    expect("fork_left", .keepLeft)
    expect("keep_right", .keepRight)
    expect("merge_left", .mergeLeft)
    expect("merge", .straight)
    expect("on_ramp_u_turn_left", .uturnLeft)
    expect("off_ramp_keep_right", .rampRight)
    expect("on_ramp_slight_left", .rampLeft)
    expect("roundabout_enter_and_exit_ccw_normal_left", .roundaboutLeft)
    expect("roundabout_enter_and_exit_cw_straight", .roundaboutStraight)
    expect("roundabout_enter_and_exit_ccw_u_turn", .roundaboutUturn)
    expect("roundabout_enter_cw", .roundaboutRight)
    expect("roundabout_enter_ccw", .roundaboutLeft)

    let trace = Data(#"{"edges":[{"speed_limit":60,"length":0.5},{"length":0.25},{"speed_limit":30,"length":1.5}]}"#.utf8)
    let segments = (try? SpeedLimitSegment.parse(traceAttributes: trace)) ?? []
    check(segments == [SpeedLimitSegment(startM: 0, endM: 500, limitKmh: 60),
                       SpeedLimitSegment(startM: 500, endM: 750, limitKmh: 0),
                       SpeedLimitSegment(startM: 750, endM: 2250, limitKmh: 30)],
          "trace_attributes edges -> cumulative segments \(segments)")
    check(segments.speedLimit(atAlongM: 0) == 60, "limit at 0 m is 60")
    check(segments.speedLimit(atAlongM: 600) == 0, "limit at 600 m is unknown (0)")
    check(segments.speedLimit(atAlongM: 1000) == 30, "limit at 1000 m is 30")
    check(segments.speedLimit(atAlongM: 99999) == 30, "limit past the end is the last segment's")

    check(SpeedAlert.state(speedKmh: 50, limitKmh: 50) == .ok, "50 in a 50 is ok")
    check(SpeedAlert.state(speedKmh: 51, limitKmh: 50) == .speeding, "51 in a 50 (margin 0) is speeding")
    check(SpeedAlert.state(speedKmh: 53, limitKmh: 50, marginKmh: 5) == .overLimit, "53 in a 50 (margin 5) is overLimit")
    check(SpeedAlert.state(speedKmh: 56, limitKmh: 50, marginKmh: 5) == .speeding, "56 in a 50 (margin 5) is speeding")
    check(SpeedAlert.state(speedKmh: 90, limitKmh: 0) == .unknown, "no limit is unknown")

    check(CameraAlert.alertDistanceM(speedKmh: 30) == 150, "camera Auto distance at 30 km/h clamps to 150 m")
    check(abs(CameraAlert.alertDistanceM(speedKmh: 60) - 250) < 0.01, "camera Auto distance at 60 km/h is 250 m")
    check(CameraAlert.alertDistanceM(speedKmh: 200) == 500, "camera Auto distance at 200 km/h clamps to 500 m")
    check(CameraAlert.isDue(distanceM: 200, speedKmh: 60, speeding: false), "camera due at 200 m / 60 km/h")
    check(!CameraAlert.isDue(distanceM: 400, speedKmh: 60, speeding: false), "camera not due at 400 m / 60 km/h")
    check(!CameraAlert.isDue(distanceM: -1, speedKmh: 60, speeding: true), "passed camera is not due")

    check(segments.segmentRemainingM(atAlongM: 100) == 400, "segment remaining at 100 m is 400 m")
    check(segments.segmentRemainingM(atAlongM: 800) == 1450, "segment remaining at 800 m is 1450 m")

    // Sustained speeding: flash only after 10 s continuous over (margin 0, limit 50).
    func at(_ s: Double) -> Date { Date(timeIntervalSince1970: s) }
    var tracker = SustainedSpeedingTracker()
    var flashing = false
    for s in 0...9 { flashing = tracker.update(speedKmh: 60, limitKmh: 50, at: at(Double(s))) }
    check(!flashing, "sustained: not flashing at 9 s over")
    flashing = tracker.update(speedKmh: 60, limitKmh: 50, at: at(10))
    check(flashing, "sustained: flashing at 10 s over")
    // A 1 s dip under the limit pauses but does not reset.
    _ = tracker.update(speedKmh: 45, limitKmh: 50, at: at(11))
    flashing = tracker.update(speedKmh: 60, limitKmh: 50, at: at(12))
    check(flashing, "sustained: 1 s dip tolerated, still flashing")
    // A long dip re-arms: underspeed for >2 s clears, then a fresh 10 s is needed.
    _ = tracker.update(speedKmh: 45, limitKmh: 50, at: at(13))
    _ = tracker.update(speedKmh: 45, limitKmh: 50, at: at(16))
    flashing = tracker.update(speedKmh: 60, limitKmh: 50, at: at(17))
    check(!flashing, "sustained: long dip re-arms, not flashing on return")
    // Short segments (required 0) flash immediately.
    var instant = SustainedSpeedingTracker(requiredSeconds: 0)
    check(instant.update(speedKmh: 60, limitKmh: 50, at: at(20)), "sustained: required 0 flashes on first over sample")
    check(!instant.update(speedKmh: 60, limitKmh: 0, at: at(21)), "sustained: unknown limit never flashes")

    // Camera dataset spike: decode the file schema and match pins onto a route.
    let datasetJSON = Data(#"""
    {"generated":"2026-12-15T00:00:00+00:00","bbox":[20.9,105.6,21.25,106.1],
     "source":"OpenStreetMap via Overpass API (ODbL)","cameras":[
      {"id":"osm:node:1","lat":21.0,"lon":105.805,"kind":"speed","dir_deg":90,"source":"osm"},
      {"id":"osm:node:2","lat":21.001,"lon":105.805,"kind":"speed","dir_deg":90,"source":"osm"},
      {"id":"osm:node:3","lat":21.0,"lon":105.815,"kind":"redLightSpeed","dir_deg":270,"source":"osm"}]}
    """#.utf8)
    let dataset = try? JSONDecoder().decode(CameraDataset.self, from: datasetJSON)
    check(dataset?.cameras.count == 3, "camera dataset decodes (3 pins)")
    let eastRoute = Route(shape: [Coordinate(lat: 21, lon: 105.80), Coordinate(lat: 21, lon: 105.81),
                                  Coordinate(lat: 21, lon: 105.82)],
                          maneuvers: [], totalTime: 300)
    let matched = dataset?.cameras.alerts(on: eastRoute) ?? []
    check(matched.count == 1 && matched.first?.pin.id == "osm:node:1",
          "camera matching keeps only the on-route, right-direction pin (got \(matched.map(\.pin.id)))")
    check(abs((matched.first?.alongM ?? -1) - 520) < 5,
          "camera along-route distance ≈520 m (got \(matched.first?.alongM ?? -1))")
    check((matched.first?.distanceFromRouteM ?? 99) < 1, "camera on the route line (<1 m off)")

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
