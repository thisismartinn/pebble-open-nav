#if canImport(AppIntents)
import AppIntents
import Foundation

enum TravelModeAppEnum: String, AppEnum {
    case motorbike
    case car
    case bicycle
    case walk

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Travel Mode"

    static var caseDisplayRepresentations: [TravelModeAppEnum: DisplayRepresentation] = [
        .motorbike: "Motorbike",
        .car: "Car",
        .bicycle: "Bicycle",
        .walk: "Walk",
    ]

    var costing: OpenMapServices.Costing {
        switch self {
        case .motorbike: .motorbike
        case .car: .car
        case .bicycle: .bicycle
        case .walk: .walk
        }
    }
}

struct RecentDestinationEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Recent Destination"
    static var defaultQuery = RecentDestinationQuery()

    let id: String
    let name: String
    let detail: String
    let lat: Double
    let lon: Double

    init(_ recent: RecentDestination) {
        self.id = recent.id
        self.name = recent.name
        self.detail = recent.detail
        self.lat = recent.lat
        self.lon = recent.lon
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: LocalizedStringResource(stringLiteral: name),
            subtitle: detail.isEmpty ? nil : LocalizedStringResource(stringLiteral: detail)
        )
    }

    var place: OpenMapServices.Place {
        OpenMapServices.Place(name: name, detail: detail, coordinate: Coordinate(lat: lat, lon: lon))
    }
}

struct RecentDestinationQuery: EntityQuery {
    func entities(for identifiers: [RecentDestinationEntity.ID]) async throws -> [RecentDestinationEntity] {
        let wanted = Set(identifiers)
        return loadRecents().filter { wanted.contains($0.id) }.map(RecentDestinationEntity.init)
    }

    func suggestedEntities() async throws -> [RecentDestinationEntity] {
        loadRecents().map(RecentDestinationEntity.init)
    }

    private func loadRecents() -> [RecentDestination] {
        guard let data = UserDefaults.standard.data(forKey: "recentDestinations"),
              let decoded = try? JSONDecoder().decode([RecentDestination].self, from: data) else {
            return []
        }
        return decoded
    }
}

struct OpenMapLinkIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Map Link"
    static var description = IntentDescription(
        "Open a Google Maps, Apple Maps, OpenStreetMap link, or coordinates in PebbleOpenNav."
    )
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Link or Coordinates")
    var link: String

    @Parameter(title: "Start Immediately", default: false)
    var startImmediately: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$link) in PebbleOpenNav") {
            \.$startImmediately
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let coordinator = AppCoordinator.shared
        coordinator.syncSearchLocation()
        let place = await coordinator.search.openMapLink(
            link,
            onAutoStart: startImmediately ? { coordinator.nav.start(to: $0) } : nil
        )
        if let place {
            if startImmediately {
                return .result(dialog: "Starting navigation to \(place.name).")
            }
            return .result(dialog: "Opened \(place.name) in PebbleOpenNav.")
        }
        return .result(dialog: "Checked link in PebbleOpenNav.")
    }
}

struct NavigateToPlaceIntent: AppIntent {
    static var title: LocalizedStringResource = "Navigate to Place"
    static var description = IntentDescription(
        "Start turn-by-turn navigation to an address, place name, or map link on your Pebble."
    )
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Destination")
    var destination: String

    @Parameter(title: "Travel Mode")
    var travelMode: TravelModeAppEnum?

    static var parameterSummary: some ParameterSummary {
        Summary("Navigate to \(\.$destination)") {
            \.$travelMode
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let coordinator = AppCoordinator.shared
        coordinator.syncSearchLocation()
        if let mode = travelMode {
            coordinator.nav.costing = mode.costing
        }
        guard let place = await coordinator.search.resolveBestPlace(for: destination) else {
            return .result(dialog: "Couldn't find \(destination).")
        }
        coordinator.search.reset()
        coordinator.nav.start(to: place)
        return .result(dialog: "Starting navigation to \(place.name).")
    }
}

struct NavigateToRecentIntent: AppIntent {
    static var title: LocalizedStringResource = "Navigate to Recent Destination"
    static var description = IntentDescription(
        "Start navigation to one of your recent destinations on your Pebble."
    )
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Recent Destination")
    var destination: RecentDestinationEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Navigate to \(\.$destination)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let coordinator = AppCoordinator.shared
        coordinator.search.reset()
        coordinator.nav.start(to: destination.place)
        return .result(dialog: "Starting navigation to \(destination.name).")
    }
}

struct StopNavigationIntent: AppIntent {
    static var title: LocalizedStringResource = "Stop Navigation"
    static var description = IntentDescription(
        "Stop the active navigation trip in PebbleOpenNav."
    )
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let nav = AppCoordinator.shared.nav
        switch nav.phase {
        case .routing:
            nav.cancel()
            return .result(dialog: "Navigation cancelled.")
        case .navigating:
            nav.stop()
            return .result(dialog: "Navigation stopped.")
        case .idle:
            return .result(dialog: "No active navigation.")
        }
    }
}

enum CameraKindAppEnum: String, AppEnum {
    case speed
    case redLight
    case ai
    case other

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Camera Type"

    static var caseDisplayRepresentations: [CameraKindAppEnum: DisplayRepresentation] = [
        .speed: "Speed",
        .redLight: "Red Light",
        .ai: "AI Camera",
        .other: "Other",
    ]

    var cameraKind: CameraKind {
        switch self {
        case .speed: .speed
        case .redLight: .redLight
        case .ai: .ai
        case .other: .other
        }
    }
}

struct MarkCameraHereIntent: AppIntent {
    static var title: LocalizedStringResource = "Mark Camera Here"
    static var description = IntentDescription(
        "Save a personal enforcement camera pin at your current location."
    )
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Camera Type", default: .speed)
    var cameraType: CameraKindAppEnum

    static var parameterSummary: some ParameterSummary {
        Summary("Mark \(\.$cameraType) camera here")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let nav = AppCoordinator.shared.nav
        guard let loc = nav.location else {
            return .result(dialog: "No GPS location yet. Open PebbleOpenNav and try again.")
        }
        let heading: Double? = (loc.course >= 0 && loc.courseAccuracy >= 0 && loc.courseAccuracy < 45 && loc.speed >= 1)
            ? loc.course
            : nil
        WarningsStore.shared.addPersonalPin(
            coordinate: Coordinate(lat: loc.coordinate.latitude, lon: loc.coordinate.longitude),
            kind: cameraType.cameraKind,
            headingDeg: heading
        )
        nav.refreshActiveRouteWarnings()
        return .result(dialog: "Saved camera pin.")
    }
}

struct PebbleOpenNavShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: NavigateToPlaceIntent(),
            phrases: [
                "Navigate with \(.applicationName)",
                "Start navigation in \(.applicationName)",
            ],
            shortTitle: "Navigate to Place",
            systemImageName: "arrow.triangle.turn.up.right.diamond.fill"
        )
        AppShortcut(
            intent: OpenMapLinkIntent(),
            phrases: [
                "Open map link in \(.applicationName)",
                "Send link to \(.applicationName)",
            ],
            shortTitle: "Open Map Link",
            systemImageName: "link"
        )
        AppShortcut(
            intent: MarkCameraHereIntent(),
            phrases: [
                "Mark camera in \(.applicationName)",
                "Save camera pin in \(.applicationName)",
            ],
            shortTitle: "Mark Camera Here",
            systemImageName: "video.badge.plus"
        )
        AppShortcut(
            intent: StopNavigationIntent(),
            phrases: [
                "Stop navigation in \(.applicationName)",
                "End route in \(.applicationName)",
            ],
            shortTitle: "Stop Navigation",
            systemImageName: "stop.circle.fill"
        )
    }
}
#endif
