import CoreLocation
import Foundation

/// Shared app state connecting SwiftUI views, custom `pebbleopennav://` URLs,
/// and iOS AppIntents / Shortcuts.
@MainActor
final class AppCoordinator: ObservableObject {
    static let shared = AppCoordinator()

    let nav = NavigationController()
    let search = SearchModel()

    private init() {
        if let loc = nav.bestKnownLocation {
            search.near = loc
        }
    }

    /// Ensures `search.near` has iOS's cached GPS fix immediately on cold launches from Shortcuts/URLs.
    func syncSearchLocation() {
        if search.near == nil, let loc = nav.bestKnownLocation {
            search.near = loc
        }
        if nav.location == nil, nav.phase == .idle {
            nav.requestLocation()
        }
    }

    func handleIncomingURL(_ url: URL) {
        syncSearchLocation()
        let action: IncomingAppAction
        if let parsed = MapLinkParser.parseAppURL(url) {
            action = parsed
        } else if MapLinkParser.parse(url.absoluteString) != nil {
            action = .openLink(url.absoluteString, startImmediately: false)
        } else {
            return
        }

        switch action {
        case .stopNavigation:
            if nav.phase == .routing {
                nav.cancel()
            } else if nav.phase == .navigating {
                nav.stop()
            }
        case .openLink(let raw, let go):
            Task {
                _ = await search.openMapLink(
                    raw,
                    onAutoStart: go ? { [weak self] place in self?.nav.start(to: place) } : nil
                )
            }
        case .routeCoordinate(let coord, let name, let go):
            if go {
                let initialName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasName = !(initialName?.isEmpty ?? true)
                let placeName = hasName
                    ? initialName!
                    : String(format: "%.5f, %.5f", coord.lat, coord.lon)
                Task {
                    var finalName = placeName
                    var detail = ""
                    if !hasName, let rev = try? await OpenMapServices.reverseGeocode(coord) {
                        if !rev.name.isEmpty { finalName = rev.name }
                        detail = rev.detail
                    }
                    let place = OpenMapServices.Place(name: finalName, detail: detail, coordinate: coord)
                    search.reset()
                    nav.start(to: place)
                }
            } else {
                let input: String
                if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                    let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
                    input = "geo:\(coord.lat),\(coord.lon)?q=\(coord.lat),\(coord.lon)(\(encoded))"
                } else {
                    input = "\(coord.lat),\(coord.lon)"
                }
                Task { _ = await search.openMapLink(input) }
            }
        case .routeQuery(let query, let go):
            if go {
                Task {
                    guard let place = await search.resolveBestPlace(for: query) else {
                        search.errorMessage = String(localized: "Couldn't find this place.")
                        return
                    }
                    search.reset()
                    nav.start(to: place)
                }
            } else {
                search.query = query
                search.search()
            }
        }
    }
}
