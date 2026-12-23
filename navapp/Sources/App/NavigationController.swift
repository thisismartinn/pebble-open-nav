import CoreLocation
import Foundation

/// Ties GPS, routing and guidance together, and publishes each step to the
/// local server the Pebble watchapp polls. GPS runs only during a trip.
/// Whether the Pebble watchapp is polling, for the Pebble section of the UI.
struct WatchLinkStatus: Equatable {
    /// The watch checked in within the last 15s: it may wait 10s between check-ins far from a
    /// turn (the `poll` hint), plus the trip over Bluetooth and through the Pebble app.
    var connected = false
    /// Last check-in, if any.
    var lastCheckIn: Date?
    /// Check-ins since the watchapp was opened (or the trip started).
    var count = 0
    /// Longest gap between check-ins while the watchapp was open.
    var longestGap: TimeInterval = 0
    /// The watchapp's version from its last check-in; nil if it didn't say (before v0.4).
    var watchappVersion: String?
}

/// Watch colour theme. Light is easier to read in sunlight on colour watches.
enum WatchTheme: String, CaseIterable, Identifiable {
    case automatic, light, dark
    var id: String { rawValue }
}

/// Recent destination stored locally in UserDefaults (at most 5 entries).
struct RecentDestination: Codable, Identifiable, Equatable, Sendable {
    var id: String { "\(name)|\(String(format: "%.4f", lat)),\(String(format: "%.4f", lon))" }
    let name: String
    let detail: String
    let lat: Double
    let lon: Double

    var place: OpenMapServices.Place {
        OpenMapServices.Place(name: name, detail: detail, coordinate: Coordinate(lat: lat, lon: lon))
    }
}

@MainActor
final class NavigationController: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle, routing, navigating
    }

    /// Shown for a few seconds when a trip ends; the sheet is back on search by then.
    struct EndNotice: Equatable, Identifiable {
        let id = UUID()
        let text: String
    }

    /// What the watch is currently being told, so it can be re-sent when a
    /// setting changes.
    private enum WatchPayload {
        case idle, routing
        case step(GuidanceUpdate, routeGeneration: Int)
        case ended(arrived: Bool)
    }

    @Published var phase: Phase = .idle
    @Published var endNotice: EndNotice?
    @Published var errorMessage: String?
    @Published var costing: OpenMapServices.Costing =
        OpenMapServices.Costing(rawValue: UserDefaults.standard.string(forKey: "costing") ?? "") ?? .motorbike {
        didSet {
            UserDefaults.standard.set(costing.rawValue, forKey: "costing")
        }
    }
    /// The app follows the phone's language (Vietnamese or English); directions
    /// from Valhalla and the texts sent to the watch use the same language.
    let vietnamese = Bundle.main.preferredLocalizations.first?.hasPrefix("vi") ?? false
    @Published var route: Route?
    @Published var update: GuidanceUpdate?
    @Published var destinationName: String?
    @Published var location: CLLocation?
    /// True between starting a trip and the first accurate fix to route from.
    @Published var awaitingFix = false
    @Published var preciseLocationOff = false
    @Published var watchLink = WatchLinkStatus()
    /// The current or last trip's log (GPS fixes, guidance, watch polls), to share after a ride.
    @Published var tripLogURL: URL?
    @Published var watchTheme: WatchTheme =
        WatchTheme(rawValue: UserDefaults.standard.string(forKey: "watchTheme") ?? "") ?? .automatic {
        didSet {
            UserDefaults.standard.set(watchTheme.rawValue, forKey: "watchTheme")
            republish()
        }
    }
    @Published var watchSound: Bool =
        UserDefaults.standard.object(forKey: "watchSound") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(watchSound, forKey: "watchSound")
            republish()
        }
    }
    @Published var speedMarginKmh: Int = {
        if let stored = UserDefaults.standard.object(forKey: "speedMarginKmh") as? Int {
            return stored
        }
        return SpeedAlert.defaultMarginKmh
    }() {
        didSet {
            UserDefaults.standard.set(speedMarginKmh, forKey: "speedMarginKmh")
            guidance?.speedMarginKmh = speedMarginKmh
        }
    }
    @Published var recents: [RecentDestination] = {
        guard let data = UserDefaults.standard.data(forKey: "recentDestinations"),
              let decoded = try? JSONDecoder().decode([RecentDestination].self, from: data) else { return [] }
        return decoded
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(recents) {
                UserDefaults.standard.set(data, forKey: "recentDestinations")
            }
        }
    }
    /// The watch link has been down for a few seconds; the footer says it's reconnecting.
    @Published var serverProblem = false
    @Published private(set) var routeCameras: [RouteCameraAlert] = []
    private var serverProblemTask: Task<Void, Never>?

    private let manager = CLLocationManager()
    private let server = StepServer()
    private var guidance: Guidance?
    private let backupMatcher = BackupRouteMatcher()
    private var tripLog: TripLog?
    private var destination: OpenMapServices.Place?
    private var routeBaseLimits: [SpeedLimitSegment] = []
    private var routeSupplementalLimits: [SpeedLimitSegment] = []
    private var routeVehicleCapKmh: Int?
    private var activeCosting: OpenMapServices.Costing = .motorbike
    /// Roads the rider turned down this trip, kept off reroutes: on each
    /// one, a point 40 m on along the route they left. The latest five.
    private var avoiding: [Coordinate] = []
    /// Identifies the current trip, so a route request from an earlier trip
    /// that finishes late is ignored.
    private var tripID: UUID?
    /// Monotonically increases per `/route` fetch so overlapping reroutes cannot race.
    private var routeRequestID = 0
    /// Goes up with every route or reroute accepted, across trips, so the watch's
    /// step ids never repeat.
    private var routeGeneration = 0
    private var lastReroute = Date.distantPast
    /// Seconds between reroutes: doubles, up to 60, while a reroute brings back the turns of the
    /// route it replaces (e.g. riding on along a one-way street the map won't route that way),
    /// and is 15 again once the rider is on the route.
    private var rerouteInterval: TimeInterval = 15
    private var statusTimer: Timer?
    private var shutdownTask: Task<Void, Never>?
    private var payload: WatchPayload = .idle
    /// The theme last sent to the watch; re-checked every second so Automatic
    /// follows sunset even when nothing else is being published.
    private var sentLight: Bool?

    /// After a trip ends, keep running this long so the watch (polling every
    /// 3s) can still fetch "ended" with the phone locked. Stopping GPS lets
    /// iOS suspend the app.
    private static let endedGracePeriod: UInt64 = 15_000_000_000

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        if let cached = bestKnownLocation {
            location = cached
        }
        server.onStateChange = { [weak self] state in
            Task { @MainActor in self?.serverStateChanged(state) }
        }
        server.onPoll = { [weak self] time, gap in
            Task { @MainActor in self?.tripLog?.poll(time: time, gap: gap) }
        }
        publish(.idle)
        server.start()
        LiveActivityController.shared.endLeftovers()  // e.g. the app was killed mid-trip
        refreshWatchStatus()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshWatchStatus()
                if self.watchIsLight != self.sentLight { self.republish() }
            }
        }
    }

    /// Call when the app comes to the foreground.
    func appBecameActive() {
        server.restart()  // the socket may have died while the app was suspended
        refreshAccuracy()
        WarningsStore.shared.updatePackIfDue()
        if phase == .idle { requestLocation() }
    }

    // MARK: Location

    /// Synchronously reads iOS's already-warm cached location (e.g. from Google Maps) if valid and recent.
    var bestKnownLocation: CLLocation? {
        if let location { return location }
        guard let cached = manager.location,
              cached.horizontalAccuracy >= 0,
              cached.horizontalAccuracy <= 1_000,
              abs(cached.timestamp.timeIntervalSinceNow) < 3_600 else {
            return nil
        }
        return cached
    }

    func requestLocation() {
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            errorMessage = String(localized: "Location is off for PebbleOpenNav. Turn it on in Settings to get directions.")
        default: manager.requestLocation()
        }
    }

    // MARK: Trip

    func start(to place: OpenMapServices.Place) {
        // Now, while the app is certainly in the foreground: ActivityKit can't start
        // one from the background, e.g. after the phone is locked during routing.
        LiveActivityController.shared.begin(destinationName: place.name)
        shutdownTask?.cancel()
        shutdownTask = nil
        recordRecent(place)
        destination = place
        destinationName = place.name
        route = nil
        update = nil
        guidance = nil
        backupMatcher.reset()
        tripID = UUID()
        avoiding = []
        phase = .routing
        awaitingFix = true
        tripLog?.close("replaced by a new trip")
        tripLog = TripLog(destination: place.name, detail: costing.rawValue)
        tripLogURL = tripLog?.url
        server.start()
        server.resetStats()
        publish(.routing)
        startGPS()
        refreshAccuracy()
        // Route from a fresh fix: `location` may be minutes old if the app was in the background.
        if let fix = location, isUsable(fix, maxAge: 10) { routeFrom(fix) }
    }

    static let maxRecents = 5

    private func recordRecent(_ place: OpenMapServices.Place) {
        let entry = RecentDestination(name: place.name, detail: place.detail,
                                      lat: place.coordinate.lat, lon: place.coordinate.lon)
        var updated = recents
        updated.removeAll {
            $0.id == entry.id ||
                ($0.name == entry.name && Coordinate(lat: $0.lat, lon: $0.lon).distance(to: place.coordinate) < 200)
        }
        updated.insert(entry, at: 0)
        if updated.count > Self.maxRecents { updated = Array(updated.prefix(Self.maxRecents)) }
        recents = updated
    }

    func removeRecents(at offsets: IndexSet) {
        var updated = recents
        for index in offsets.sorted(by: >) where updated.indices.contains(index) {
            updated.remove(at: index)
        }
        recents = updated
    }

    func clearRecents() {
        recents = []
    }

    /// Cancels a trip that is still finding its route.
    func cancel() {
        tripID = nil
        destination = nil
        destinationName = nil
        routeCameras = []
        routeBaseLimits = []
        routeSupplementalLimits = []
        routeVehicleCapKmh = nil
        backupMatcher.reset()
        awaitingFix = false
        phase = .idle
        publish(.idle)
        LiveActivityController.shared.end(arrived: false)
        stopGPS()
        tripLog?.event("end", "cancelled")
        closeTripLog()
    }

    func stop() {
        finish(arrived: false)
    }

    func refreshActiveRouteWarnings() {
        guard phase == .navigating, let activeRoute = route, let activeGuidance = guidance,
              activeCosting != .walk && activeCosting != .bicycle else { return }
        let ds = WarningsStore.shared.dataset(for: activeRoute.shape)
        let resolved = WarningResolver.resolve(dataset: ds, on: activeRoute, costing: activeCosting)
        routeSupplementalLimits = resolved.supplementalLimits
        routeVehicleCapKmh = resolved.vehicleSpeedCapKmh
        routeCameras = resolved.cameras
        let effective = WarningResolver.effectiveSpeedLimits(
            base: routeBaseLimits,
            supplemental: resolved.supplementalLimits,
            costing: activeCosting,
            explicitCapKmh: resolved.vehicleSpeedCapKmh
        )
        self.route?.speedLimits = effective
        activeGuidance.updateSpeedLimits(effective)
        activeGuidance.updateMatchedCameras(resolved.cameras)
        if let fixNow = location { handle(fixNow) }
    }

    private func routeFrom(_ fix: CLLocation) {
        awaitingFix = false
        let trip = tripID
        Task { await fetchRoute(from: fix, trip: trip) }
    }

    private func fetchRoute(from fix: CLLocation, trip: UUID?) async {
        guard let trip, trip == tripID, let destination else { return }
        routeRequestID += 1
        let requestID = routeRequestID
        // Already moving: start the route the way the rider is going. Without it a reroute
        // can begin by sending them back the way they came.
        let heading = OpenMapServices.heading(course: fix.course, courseAccuracy: fix.courseAccuracy, speed: fix.speed)
        do {
            let from = Coordinate(lat: fix.coordinate.latitude, lon: fix.coordinate.longitude)
            let tripCosting = costing
            let result = try await OpenMapServices.routeWithBackups(
                from: from, to: destination.coordinate, costing: tripCosting,
                language: vietnamese ? "vi-VN" : "en-US", heading: heading, avoiding: avoiding
            )
            guard trip == tripID, requestID == routeRequestID else { return }  // trip ended or a newer request superseded this
            let route = result.primary
            backupMatcher.minSpeed = tripCosting == .walk ? 0.5 : 1.5
            backupMatcher.setBackups(result.backups, clearCooldown: guidance == nil)
            // The same turns as before: keep the step ids, so the watch doesn't buzz for a route
            // that didn't change, and wait longer before the next try.
            let sameTurns = guidance != nil && self.route.map {
                Self.turns(of: route, from: 1) == Self.turns(of: $0, from: update?.maneuverIndex ?? 1)
            } == true
            tripLog?.event(guidance == nil ? "route" : "reroute", String(
                format: "%.0f m, %.0fs, %d maneuvers, %d turns", route.totalLength, route.totalTime,
                route.maneuvers.count, route.turns)
                + (result.backups.isEmpty ? "" : ", \(result.backups.count) backups")
                + (avoiding.isEmpty ? "" : ", avoiding \(avoiding.count)")
                + (heading.map { ", heading \($0)" } ?? "") + (sameTurns ? ", same turns" : ""))
            rerouteInterval = sameTurns ? min(rerouteInterval * 2, 60) : 15

            activateRoute(route, fix: fix, trip: trip, requestID: requestID,
                          costing: tripCosting, sameTurns: sameTurns)
            if let location { handle(location) }
        } catch {
            guard trip == tripID, requestID == routeRequestID else { return }
            tripLog?.event("route failed", error.localizedDescription)
            if phase == .routing {
                errorMessage = error.localizedDescription
                cancel()
            }
            // A failed reroute keeps the current route; the next off-route fix retries.
        }
    }

    private func activateRoute(_ route: Route, fix: CLLocation, trip: UUID, requestID: Int,
                               costing tripCosting: OpenMapServices.Costing, sameTurns: Bool) {
        var resolvedRoute = route
        let resolvedWarnings: ResolvedRouteWarnings
        if tripCosting != .walk && tripCosting != .bicycle {
            let ds = WarningsStore.shared.dataset(for: resolvedRoute.shape)
            resolvedWarnings = WarningResolver.resolve(dataset: ds, on: resolvedRoute, costing: tripCosting)
            resolvedRoute.speedLimits = WarningResolver.effectiveSpeedLimits(
                base: [],
                supplemental: resolvedWarnings.supplementalLimits,
                costing: tripCosting,
                explicitCapKmh: resolvedWarnings.vehicleSpeedCapKmh
            )
        } else {
            resolvedWarnings = ResolvedRouteWarnings(cameras: [], supplementalLimits: [], vehicleSpeedCapKmh: nil)
        }
        routeBaseLimits = []
        routeSupplementalLimits = resolvedWarnings.supplementalLimits
        routeVehicleCapKmh = resolvedWarnings.vehicleSpeedCapKmh
        activeCosting = tripCosting
        routeCameras = resolvedWarnings.cameras

        self.route = resolvedRoute
        let next = Guidance(route: resolvedRoute)
        next.updateMatchedCameras(resolvedWarnings.cameras)
        next.speed = guidance?.speed ?? 0  // keep the watch predicting across a reroute
        next.speedMarginKmh = speedMarginKmh
        next.startTime = fix.timestamp  // the rider has moved on while the route was fetched
        if tripCosting == .walk {  // walking GPS speeds hover around 1 m/s
            next.offRouteMinSpeed = 0.5
            next.switchMinSpeed = 0.5
        }
        guidance = next
        if !sameTurns { routeGeneration += 1 }
        if phase == .routing { LiveActivityController.shared.start(destinationName: destinationName ?? "") }
        phase = .navigating
        if !resolvedWarnings.cameras.isEmpty {
            tripLog?.event("cameras", "\(resolvedWarnings.cameras.count) matched")
        }

        // Fetch speed limits in the background so initial routing and reroutes never block on /trace_attributes.
        if tripCosting != .walk && tripCosting != .bicycle {
            Task { [weak self] in
                guard let limits = try? await OpenMapServices.speedLimits(for: resolvedRoute, costing: tripCosting),
                      !limits.isEmpty else { return }
                await MainActor.run {
                    guard let self, self.tripID == trip, self.routeRequestID == requestID,
                          self.phase == .navigating, let activeGuidance = self.guidance else { return }
                    self.routeBaseLimits = limits
                    let effective = WarningResolver.effectiveSpeedLimits(
                        base: limits,
                        supplemental: self.routeSupplementalLimits,
                        costing: tripCosting,
                        explicitCapKmh: self.routeVehicleCapKmh
                    )
                    self.route?.speedLimits = effective
                    activeGuidance.updateSpeedLimits(effective)
                    let zones = effective.filter { $0.limitKmh > 0 }.count
                    self.tripLog?.event("speed limits", "\(zones) zones")
                    if let fixNow = self.location { self.handle(fixNow) }
                }
            }
        }
    }

    /// The next two turns' texts from maneuver `index` on, to tell whether a reroute changed anything.
    private static func turns(of route: Route, from index: Int) -> [String] {
        route.maneuvers.dropFirst(index).prefix(2).map(\.instruction)
    }

    /// Logs a fix as Core Location delivered it, before `handle` decides whether to use it.
    private func log(_ fix: CLLocation) {
        guard tripID != nil else { return }
        tripLog?.fix(time: fix.timestamp, lat: fix.coordinate.latitude, lon: fix.coordinate.longitude,
                     accuracy: fix.horizontalAccuracy, speed: fix.speed, course: fix.course,
                     speedAccuracy: fix.speedAccuracy, courseAccuracy: fix.courseAccuracy,
                     detail: isUsable(fix, maxAge: 10) ? "" : "skipped")
    }

    private func handle(_ fix: CLLocation) {
        location = fix
        let usable = isUsable(fix, maxAge: 10)
        if phase == .routing, awaitingFix, usable {
            routeFrom(fix)
            return
        }
        guard phase == .navigating, let guidance, usable else { return }
        let here = Coordinate(lat: fix.coordinate.latitude, lon: fix.coordinate.longitude)
        let course = fix.course >= 0 && fix.speed > 2 && fix.courseAccuracy >= 0 && fix.courseAccuracy < 45
            ? fix.course : nil
        // Doppler speed from the GPS; without it guidance estimates it from progress along the route.
        // The raw one, however inaccurate, still tells whether we're moving, for rerouting.
        let speed = fix.speed >= 0 && fix.speedAccuracy >= 0 && fix.speedAccuracy < 3 ? fix.speed : nil
        guard let u = guidance.update(here, accuracy: fix.horizontalAccuracy, course: course,
                                      speed: speed, reportedSpeed: fix.speed, time: fix.timestamp) else { return }
        tripLog?.guidance(u)
        update = u
        if u.arrived {
            finish(arrived: true)
            return
        }
        let onPrimary = !u.held && u.distanceFromRoute <= max(guidance.offRouteDistance, fix.horizontalAccuracy)
        let backupCourse = fix.course >= 0 && fix.speed >= backupMatcher.minSpeed
            && fix.courseAccuracy >= 0 && fix.courseAccuracy < 45 ? fix.course : nil
        let evalSpeed = max(speed ?? 0, fix.speed)
        if let backupRoute = backupMatcher.evaluate(
            location: here, accuracy: fix.horizontalAccuracy, course: backupCourse,
            speed: evalSpeed, primaryDistance: u.distanceFromRoute, onPrimary: onPrimary, time: fix.timestamp
        ), let trip = tripID {
            routeRequestID += 1
            let requestID = routeRequestID
            lastReroute = Date()
            rerouteInterval = 15
            tripLog?.event("backup route", String(
                format: "%.0f m, %.0fs, %d maneuvers, %d turns",
                backupRoute.totalLength, backupRoute.totalTime, backupRoute.maneuvers.count, backupRoute.turns))
            activateRoute(backupRoute, fix: fix, trip: trip, requestID: requestID,
                          costing: activeCosting, sameTurns: false)
            handle(fix)
            return
        }
        publish(.step(u, routeGeneration: routeGeneration))
        LiveActivityController.shared.update(u, vietnamese: vietnamese)
        if !u.needsReroute, u.distanceFromRoute <= guidance.offRouteDistance { rerouteInterval = 15 }
        if u.needsReroute, !backupMatcher.isConfirming, Date().timeIntervalSince(lastReroute) > rerouteInterval {
            lastReroute = Date()
            if let refused = refusedRoad(u, here: here) {
                avoiding = Array((avoiding + [refused]).suffix(5))
                tripLog?.event("avoiding", String(format: "%.6f,%.6f", refused.lat, refused.lon))
            }
            tripLog?.event("reroute requested")
            let trip = tripID
            Task { await fetchRoute(from: fix, trip: trip) }
        }
    }

    /// Where the rider left the route, the road the route went on along: 40 m past the last
    /// point they were on it (the update holds that while off route), or further when that
    /// is within 25 m of them, which could put their own road off limits. Nil within 60 m
    /// of the destination, where the route has to go, and while they're under 50 m from the
    /// route: GPS drift between tall buildings can reach 25 m, and then they haven't left it.
    private func refusedRoad(_ u: GuidanceUpdate, here: Coordinate) -> Coordinate? {
        guard let route = guidance?.route, u.distanceFromRoute >= 50 else { return nil }
        for ahead in [40.0, 70.0] {
            let along = u.along + ahead
            guard along < route.totalLength - 60 else { return nil }
            let point = Route.point(at: along, shape: route.shape, cumulative: route.cumulative)
            if point.distance(to: here) >= 25 { return point }
        }
        return nil
    }

    /// Straight back to search, with a short notice. The watch keeps getting "ended"
    /// until the next trip starts, so it still shows its end screen even if it polls late.
    private func finish(arrived: Bool) {
        publish(.ended(arrived: arrived))
        tripLog?.event("end", arrived ? "arrived" : "stopped on phone")
        LiveActivityController.shared.end(arrived: arrived)
        endNotice = EndNotice(text: arrived ? String(localized: "You have arrived") : String(localized: "Navigation ended"))
        phase = .idle
        route = nil
        routeCameras = []
        routeBaseLimits = []
        routeSupplementalLimits = []
        routeVehicleCapKmh = nil
        update = nil
        destination = nil
        destinationName = nil
        guidance = nil
        backupMatcher.reset()
        tripID = nil
        awaitingFix = false
        shutdownTask?.cancel()
        shutdownTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.endedGracePeriod)
            guard let self, !Task.isCancelled, self.tripID == nil else { return }
            self.stopGPS()
            self.closeTripLog()
        }
    }

    /// Stops logging; the file stays for sharing (`tripLogURL`).
    private func closeTripLog() {
        tripLog?.close()
        tripLog = nil
    }

    private func isUsable(_ fix: CLLocation, maxAge: TimeInterval) -> Bool {
        fix.horizontalAccuracy >= 0 && fix.horizontalAccuracy < 100
            && -fix.timestamp.timeIntervalSinceNow < maxAge
    }

    // MARK: GPS

    private func startGPS() {
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = kCLDistanceFilterNone
        #if os(iOS)
        manager.activityType = .otherNavigation
        // Keeps GPS, and with it this app and its local server, running while
        // the phone is locked. Needs the "location" background mode.
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
        #endif
        manager.startUpdatingLocation()
    }

    private func stopGPS() {
        manager.stopUpdatingLocation()
        #if os(iOS)
        manager.allowsBackgroundLocationUpdates = false
        #endif
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    /// With Precise Location off, fixes are kilometres off and turn-by-turn can't work.
    /// Ask for full accuracy for this trip, and tell the user if it stays off.
    private func refreshAccuracy() {
        let reduced = manager.accuracyAuthorization == .reducedAccuracy
            && manager.authorizationStatus != .notDetermined
        preciseLocationOff = reduced
        if reduced, phase == .routing || phase == .navigating {
            manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: "Navigation")
        }
    }

    // MARK: Watch link

    private func publish(_ newPayload: WatchPayload) {
        payload = newPayload
        republish()
    }

    private func republish() {
        let light = watchIsLight
        sentLight = light
        let ctx = WatchContext(vietnamese: vietnamese, light: light,
                               automaticTheme: watchTheme == .automatic, sound: watchSound)
        let body: [String: Any]
        switch payload {
        case .idle: body = WatchStep.idle(ctx)
        case .routing: body = WatchStep.routing(ctx)
        case .step(let u, let generation): body = WatchStep.step(u, routeGeneration: generation, ctx)
        case .ended(let arrived): body = WatchStep.ended(arrived: arrived, ctx)
        }
        server.publish(body)
        tripLog?.publish(body)
    }

    /// Automatic: light between sunrise and sunset where you are (6:00–18:00
    /// until there's a location). Re-evaluated on every GPS fix during a trip,
    /// so it switches at sunset mid-ride.
    var watchIsLight: Bool {
        switch watchTheme {
        case .light: return true
        case .dark: return false
        case .automatic:
            guard let c = location?.coordinate else {
                return (6..<18).contains(Calendar.current.component(.hour, from: Date()))
            }
            return Sun.isUp(at: Date(), at: Coordinate(lat: c.latitude, lon: c.longitude))
        }
    }

    private func serverStateChanged(_ state: StepServer.State) {
        switch state {
        case .running:
            serverProblemTask?.cancel()
            serverProblemTask = nil
            serverProblem = false
        case .starting: break
        case .failed(let message):
            tripLog?.event("watch link", message)
            // The server retries every 2 s and usually recovers at once: only a link that
            // stays down is worth mentioning.
            guard serverProblemTask == nil, !serverProblem else { break }
            serverProblemTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                self.serverProblem = true
                self.serverProblemTask = nil
            }
        }
    }

    /// Runs every second. Assigns only on a change: every assignment to a @Published
    /// property redraws the views observing it, map included.
    private func refreshWatchStatus() {
        let stats = server.pollStats
        let status = stats.last.map {
            WatchLinkStatus(connected: Date().timeIntervalSince($0) < 15, lastCheckIn: $0,
                            count: stats.count, longestGap: stats.maxGap, watchappVersion: stats.version)
        } ?? WatchLinkStatus()
        if status != watchLink { watchLink = status }
    }
}

extension NavigationController: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let fix = locations.last else { return }
        Task { @MainActor in
            self.log(fix)
            self.handle(fix)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Transient GPS errors are common (e.g. indoors); the next fix recovers.
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.refreshAccuracy()
            switch self.manager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways: self.manager.requestLocation()
            default: break
            }
        }
    }
}
