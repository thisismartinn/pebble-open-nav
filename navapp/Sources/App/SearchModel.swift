import CoreLocation
import Foundation
import MapKit
import SwiftUI

/// Place search for the destination picker: Apple Maps suggestions as you type,
/// a full Apple Maps search on submit, and Photon (OpenStreetMap) for queries
/// that start with a house number ("54 Liễu Giai"), which Apple Maps often
/// misses in Vietnam. Also holds the place tapped on the map, for the place card.
@MainActor
final class SearchModel: NSObject, ObservableObject {
    @Published var query = "" {
        didSet { if query != oldValue { queryChanged() } }
    }
    /// Apple Maps type-ahead suggestions for `query`.
    @Published private(set) var suggestions: [MKLocalSearchCompletion] = []
    /// Apple Maps results of the last submitted search.
    @Published private(set) var results: [OpenMapServices.Place] = []
    /// Photon results for a query starting with a house number.
    @Published private(set) var addressResults: [OpenMapServices.Place] = []
    @Published private(set) var searching = false
    @Published private(set) var resolvingLink = false
    @Published private(set) var detectedMapInput: ParsedMapLink?
    /// The last query that finished searching, to tell "no results" from "not searched yet".
    @Published private(set) var lastSearch: String?
    @Published var errorMessage: String?
    /// The Apple Maps place selected on the map, and the card describing it.
    @Published var selectedFeature: MapFeature?
    @Published private(set) var card: PlaceDetails?

    /// Where to bias results; set from the controller's latest location.
    var near: CLLocation? {
        didSet {
            guard let near else { return }
            if let oldValue, oldValue.distance(from: near) < 1000 { return }
            completer.region = region(around: near)
        }
    }

    private let completer = MKLocalSearchCompleter()
    private var searchTask: Task<Void, Never>?
    private var addressTask: Task<Void, Never>?
    private var reverseTask: Task<Void, Never>?
    private var activeWebTask: Task<MapLinkParser.EmbedPlace?, Never>?
    private var linkRequestID = 0
    private var cityCenters: [String: Coordinate] = [:]
    private var lookup: MKMapItemRequest?

    /// Radius of the area results are biased to.
    private static let biasMeters: CLLocationDistance = 50_000

    override init() {
        super.init()
        completer.delegate = self
        // Addresses and places only: each suggestion then resolves to a single place.
        completer.resultTypes = [.address, .pointOfInterest]
        WebMapResolver.prewarm()
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// True when the list should show the submitted search's results rather than suggestions.
    var showsResults: Bool { lastSearch != nil && lastSearch == trimmedQuery }

    private func region(around location: CLLocation) -> MKCoordinateRegion {
        MKCoordinateRegion(center: location.coordinate,
                           latitudinalMeters: Self.biasMeters, longitudinalMeters: Self.biasMeters)
    }

    /// "54 Liễu Giai": Apple Maps rarely knows house numbers here, so ask Photon too.
    static func startsWithHouseNumber(_ text: String) -> Bool {
        text.first?.isNumber ?? false
    }

    // MARK: Typing

    private func queryChanged() {
        let text = trimmedQuery
        // A submitted search is for the old text: drop it and show suggestions again.
        searchTask?.cancel()
        searching = false
        addressTask?.cancel()
        guard !text.isEmpty else {
            detectedMapInput = nil
            completer.cancel()
            suggestions = []
            addressResults = []
            lastSearch = nil
            return
        }
        detectedMapInput = MapLinkParser.parse(text)
        if detectedMapInput != nil {
            completer.cancel()
            suggestions = []
            addressResults = []
            lastSearch = nil
            return
        }
        let searchText = ParsedMapLink.normalizedStreet(text)
        completer.queryFragment = searchText
        guard Self.startsWithHouseNumber(searchText) else {
            addressResults = []
            return
        }
        // Photon is a shared free service: wait for a pause in typing.
        let bias = near.map { Coordinate($0.coordinate) }
        addressTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            let places = try? await OpenMapServices.search(searchText, near: bias)
            guard !Task.isCancelled, text == trimmedQuery else { return }
            addressResults = places ?? []
        }
    }

    // MARK: Submit

    func search() {
        let text = trimmedQuery
        guard !text.isEmpty else {
            results = []
            addressResults = []
            lastSearch = nil
            return
        }
        if MapLinkParser.parse(text) != nil {
            Task { _ = await openMapLink(text) }
            return
        }
        searchTask?.cancel()
        addressTask?.cancel()
        searching = true
        let searchText = ParsedMapLink.normalizedStreet(text)
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = searchText
        request.resultTypes = [.address, .pointOfInterest]
        let searchRegion = near.map { region(around: $0) }
        if let searchRegion { request.region = searchRegion }
        let bias = near.map { Coordinate($0.coordinate) }
        let withAddress = Self.startsWithHouseNumber(searchText)
        searchTask = Task {
            async let apple = Self.appleSearch(request)
            async let photon = withAddress ? Self.photonSearch(searchText, near: bias) : .success([])
            async let geocoded = withAddress ? Self.appleGeocode(searchText, region: searchRegion, bias: bias) : []
            let (appleResult, photonResult, geocodedPlaces) = await (apple, photon, geocoded)
            // Also nothing for a query that changed meanwhile: no stale places, no alert.
            guard !Task.isCancelled, text == trimmedQuery else { return }
            searching = false
            let applePlaces = (try? appleResult.get()) ?? []
            results = Self.mergeUnique(geocodedPlaces, with: applePlaces)
            addressResults = (try? photonResult.get()) ?? []
            // One working source is enough; only complain when there's nothing to show.
            if results.isEmpty, addressResults.isEmpty {
                for case .failure(let error) in [appleResult, photonResult] {
                    errorMessage = Self.message(for: error)
                    return
                }
            }
            lastSearch = text
        }
    }

    // MARK: Map links & Shortcuts

    /// Parses and resolves a shared/pasted map link or coordinate string.
    /// Without `onAutoStart`, opens a PlaceCard so the rider can confirm with Go.
    @discardableResult
    func openMapLink(_ rawInput: String,
                     onAutoStart: ((OpenMapServices.Place) -> Void)? = nil) async -> OpenMapServices.Place? {
        linkRequestID += 1
        let requestID = linkRequestID
        dismissCard()
        resolvingLink = true
        defer {
            if linkRequestID == requestID {
                activeWebTask?.cancel()
                activeWebTask = nil
                resolvingLink = false
            }
        }

        guard let parsed = await MapLinkParser.resolve(rawInput) else {
            guard linkRequestID == requestID else { return nil }
            errorMessage = String(localized: "Couldn't read a location from this link.")
            return nil
        }

        let webURL = parsed.coordinate == nil ? (parsed.resolvedURL ?? parsed.shortURL) : nil
        let embedReq = webURL.flatMap(MapLinkParser.embedRequest(for:))
        var triedEmbed = false
        var found: (place: OpenMapServices.Place, approximate: Bool)?

        // Fast path: when a Google Maps link carries a unique ftid/cid, fetch the ~2–4 KB
        // zero-JS /maps/embed payload directly before touching Apple Maps or WKWebView.
        if let webURL, embedReq?.hasPlaceID == true {
            triedEmbed = true
            let task = Task { await MapLinkParser.resolveEmbed(for: webURL) }
            activeWebTask = task
            let embed = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            if linkRequestID == requestID { activeWebTask = nil }
            guard linkRequestID == requestID else { return nil }
            if let embed, !MapLinkParser.isPlaceholderCoordinate(lat: embed.coordinate.lat, lon: embed.coordinate.lon) {
                found = await Self.webResolvedPlace(embed: embed, parsed: parsed, fallback: nil)
                guard linkRequestID == requestID else { return nil }
            }
        }

        if found == nil {
            let cityCenter: Coordinate? = parsed.coordinate == nil
                ? await resolveCityCenter(for: parsed.addressCity)
                : nil
            guard linkRequestID == requestID else { return nil }

            let isPlausibleWebCoord: (Coordinate) -> Bool = { coord in
                guard !MapLinkParser.isPlaceholderCoordinate(lat: coord.lat, lon: coord.lon) else { return false }
                if let cityCenter, coord.distance(to: cityCenter) > 150_000 { return false }
                return true
            }

            // Start /maps/embed -> WKWebView fallback in parallel with Steps 2–3 if Step 1 misses.
            var webTask: Task<MapLinkParser.EmbedPlace?, Never>?
            let alreadyTriedEmbed = triedEmbed
            func startWebFallbackIfNeeded() {
                if let webURL, webTask == nil {
                    let task = Task<MapLinkParser.EmbedPlace?, Never> {
                        if !alreadyTriedEmbed,
                           let embed = await MapLinkParser.resolveEmbed(for: webURL),
                           isPlausibleWebCoord(embed.coordinate) {
                            return embed
                        }
                        if Task.isCancelled { return nil }
                        if let coord = await WebMapResolver.resolveCoordinate(for: webURL, near: cityCenter),
                           isPlausibleWebCoord(coord) {
                            return MapLinkParser.EmbedPlace(coordinate: coord)
                        }
                        return nil
                    }
                    webTask = task
                    activeWebTask = task
                }
            }

            found = await place(for: parsed, cityCenter: cityCenter, onStep1Miss: startWebFallbackIfNeeded)
            guard linkRequestID == requestID else {
                webTask?.cancel()
                return nil
            }

            if let existing = found, !existing.approximate {
                // Exact hit from Apple Maps / OSM: cancel any speculative fallback work immediately.
                webTask?.cancel()
                webTask = nil
                activeWebTask = nil
            }

            // Wait for the in-flight fallback whenever we have no result or only an approximate area,
            // so we never flash an unverified pin (or let the rider tap Go on it) while the exact
            // pin is still resolving. Falls back to `found` if embed and WebView both fail or time out.
            if found == nil || found?.approximate == true {
                startWebFallbackIfNeeded()
                if let pendingWeb = webTask {
                    let resolvedEmbed = await withTaskCancellationHandler {
                        await pendingWeb.value
                    } onCancel: {
                        pendingWeb.cancel()
                    }
                    if let resolvedEmbed, isPlausibleWebCoord(resolvedEmbed.coordinate) {
                        found = await Self.webResolvedPlace(embed: resolvedEmbed, parsed: parsed, fallback: found?.place)
                    }
                    webTask = nil
                    activeWebTask = nil
                }
            }
            guard linkRequestID == requestID else { return nil }
        }

        guard let found else {
            // Fallback D: if we parsed a place name or street from the link, pre-fill search so
            // the rider can pick the right result in one tap instead of hitting a dead-end error.
            if let fallbackQuery = [parsed.businessName, parsed.normalizedAddressStreet, parsed.displayName]
                .compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
                .first(where: { !$0.isEmpty && MapLinkParser.parse($0) == nil }) {
                query = fallbackQuery
                search()
                return nil
            }
            errorMessage = parsed.coordinate == nil && parsed.lookupQueries.isEmpty
                ? String(localized: "Couldn't read a location from this link.")
                : String(localized: "Couldn't find this place.")
            return nil
        }

        if let onAutoStart {
            reset()
            onAutoStart(found.place)
            return found.place
        }

        reverseTask?.cancel()
        lookup?.cancel()
        lookup = nil
        searchTask?.cancel()
        addressTask?.cancel()
        completer.cancel()
        suggestions = []
        results = []
        addressResults = []
        lastSearch = nil
        query = ""
        detectedMapInput = nil
        selectedFeature = nil

        let details = PlaceDetails(
            name: found.place.name,
            category: found.approximate ? String(localized: "Approximate Area") : String(localized: "Shared Location"),
            address: found.place.detail.isEmpty ? nil : found.place.detail,
            coordinate: CLLocationCoordinate2D(latitude: found.place.coordinate.lat,
                                               longitude: found.place.coordinate.lon)
        )
        card = details
        return details.place
    }

    private func resolveCityCenter(for city: String?) async -> Coordinate? {
        guard let raw = city?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let key = raw.lowercased()
        if let cached = cityCenters[key] { return cached }
        let searchRegion = near.map { region(around: $0) }
        let bias = near.map { Coordinate($0.coordinate) }
        let hits = await Self.appleGeocode(raw, region: searchRegion, bias: bias)
        if let coord = hits.first(where: {
            !MapLinkParser.isPlaceholderCoordinate(lat: $0.coordinate.lat, lon: $0.coordinate.lon)
        })?.coordinate {
            cityCenters[key] = coord
            return coord
        }
        return nil
    }

    private static func webResolvedPlace(
        embed: MapLinkParser.EmbedPlace,
        parsed: ParsedMapLink,
        fallback: OpenMapServices.Place?
    ) async -> (place: OpenMapServices.Place, approximate: Bool) {
        let coord = embed.coordinate
        let coordText = String(format: "%.5f, %.5f", coord.lat, coord.lon)
        let name: String
        let detail: String
        if let preferredName = parsed.businessName ?? embed.name ?? parsed.displayName {
            name = preferredName
            detail = parsed.displayAddress ?? embed.address ?? fallback?.detail ?? coordText
        } else if let fallback {
            name = fallback.name
            detail = parsed.displayAddress ?? embed.address ?? fallback.detail
        } else {
            let reverse = try? await OpenMapServices.reverseGeocode(coord)
            var revName = reverse?.name ?? ""
            if revName == String(localized: "Unnamed place") { revName = "" }
            name = revName.isEmpty ? String(localized: "Shared Location") : revName
            let revDetail = reverse?.detail ?? ""
            detail = parsed.displayAddress ?? embed.address ?? (revDetail.isEmpty ? coordText : revDetail)
        }
        return (OpenMapServices.Place(name: name, detail: detail, coordinate: coord), false)
    }

    /// Turns a parsed link into a place. In order:
    ///  1. Apple Maps business-name search (full name, then shortened name before `&`/`-`/`(`).
    ///     When the link has coordinates, only hits within `LinkLookup.toleranceMeters` count;
    ///     without coordinates, prefer hits matching the house number + road, or at least the road.
    ///  2. Road-verified address lookup (full street, then alley-only, then road-only) so a fuzzy
    ///     hit on a different street (e.g. "Quảng Khánh" for "Ngọc Khánh") can never become an anchor.
    ///  3. Business search anchored to the validated alley/road coordinate.
    ///  4. Validated anchor (approximate), unanchored business match in the same city, or link coordinates.
    private func place(
        for parsed: ParsedMapLink,
        cityCenter: Coordinate? = nil,
        onStep1Miss: (() -> Void)? = nil
    ) async -> (place: OpenMapServices.Place, approximate: Bool)? {
        let target = parsed.coordinate
        let searchBias = target ?? cityCenter
        let businessName = parsed.businessName
        let shortName = parsed.shortBusinessName
        let street = parsed.normalizedAddressStreet
        let houseNumber = street.flatMap(LinkLookup.houseNumber(in:))
        let road = parsed.roadName
        let ward = parsed.addressWard
        let city = parsed.addressCity

        func isInExpectedRegion(_ place: OpenMapServices.Place) -> Bool {
            if MapLinkParser.isPlaceholderCoordinate(lat: place.coordinate.lat, lon: place.coordinate.lon) {
                return false
            }
            if target != nil { return true }
            if let cityCenter {
                return place.coordinate.distance(to: cityCenter) <= 120_000
            }
            if let city {
                if LinkLookup.matchesCity(city, in: place) { return true }
                if let ward, LinkLookup.matchesRoad(ward, in: place) { return true }
                if let near { return place.coordinate.distance(to: Coordinate(near.coordinate)) <= 120_000 }
                return false
            }
            if road != nil, let near {
                return place.coordinate.distance(to: Coordinate(near.coordinate)) <= 200_000
            }
            return true
        }

        func result(_ hit: OpenMapServices.Place, approximate: Bool? = nil) -> (place: OpenMapServices.Place, approximate: Bool) {
            // The sender's pin is more exact than the hit's street-level point.
            let coordinate = (parsed.isExactPin ? target : nil) ?? hit.coordinate
            // Show the sender's name and address: Apple Maps / OSM know the street or alley but
            // often lack the house number, which the hit's own name would drop.
            return (OpenMapServices.Place(name: parsed.displayName ?? hit.name,
                                          detail: parsed.displayAddress ?? hit.detail,
                                          coordinate: coordinate),
                    approximate ?? (target != nil && !parsed.isExactPin))
        }

        // 1. Apple Maps business search first.
        var businessHits: [OpenMapServices.Place] = []
        if let businessName {
            let fullHits = (await searchAppleBusiness(businessName, road: road, biasCenter: searchBias))
                .filter(isInExpectedRegion)
            businessHits = Self.mergeUnique(businessHits, with: fullHits)
            if let hit = Self.pickBusiness(from: fullHits, name: businessName, target: target,
                                           houseNumber: houseNumber, road: road, ward: ward) {
                return result(hit, approximate: target != nil && !parsed.isExactPin)
            }
            if let shortName {
                let shortHits = (await searchAppleBusiness(shortName, road: road, biasCenter: searchBias))
                    .filter(isInExpectedRegion)
                businessHits = Self.mergeUnique(businessHits, with: shortHits)
                if let hit = Self.pickBusiness(from: shortHits, name: shortName, target: target,
                                               houseNumber: houseNumber, road: road, ward: ward) {
                    return result(hit, approximate: target != nil && !parsed.isExactPin)
                }
            }
        }

        // Step 1 missed: allow the caller to start speculative fallback work in parallel with Steps 2–3.
        onStep1Miss?()

        // 2. Address lookup with road verification.
        var validatedAnchor: OpenMapServices.Place?
        if let street {
            let hits = (await lookupPlaces(street, city: city, biasCenter: searchBias, includeAddressServices: true))
                .filter(isInExpectedRegion)
            if let houseNumber,
               let hit = LinkLookup.pick(from: hits, near: target, houseNumber: houseNumber, road: road) {
                return result(hit)
            }
            if let road {
                validatedAnchor = LinkLookup.pick(from: hits, near: target, road: road)
            } else {
                validatedAnchor = LinkLookup.pickNamedAnchor(from: hits, query: street, near: target, ward: ward)
            }
            if validatedAnchor == nil, let alley = parsed.alleyQuery {
                let alleyHits = (await lookupPlaces(alley, city: city, biasCenter: searchBias, includeAddressServices: true))
                    .filter(isInExpectedRegion)
                validatedAnchor = LinkLookup.pick(from: alleyHits, near: target, road: road)
            }
            if validatedAnchor == nil, let road {
                let roadQuery = city.map { "\(road), \($0)" } ?? road
                let roadHits = (await lookupPlaces(roadQuery, city: nil, biasCenter: searchBias, includeAddressServices: true))
                    .filter(isInExpectedRegion)
                validatedAnchor = LinkLookup.pick(from: roadHits, near: target, road: road)
            }
        }

        func matchesAnyName(_ place: OpenMapServices.Place) -> Bool {
            if let businessName, LinkLookup.matchesBusinessName(businessName, in: place) { return true }
            if let shortName, LinkLookup.matchesBusinessName(shortName, in: place) { return true }
            return false
        }

        // 3. Anchor business search to the validated alley/road coordinate.
        if target == nil, let businessName, let anchor = validatedAnchor {
            let named = businessHits.filter(matchesAnyName)
            if let hit = LinkLookup.pick(from: named, near: anchor.coordinate, tolerance: 1_500) {
                return result(hit, approximate: false)
            }
            let anchoredHits = await searchAppleBusiness(shortName ?? businessName, road: nil,
                                                         biasCenter: anchor.coordinate, biasRadius: 2_000)
            let anchoredNamed = anchoredHits.filter(matchesAnyName)
            if let hit = LinkLookup.pick(from: anchoredNamed, near: anchor.coordinate, tolerance: 1_500) {
                return result(hit, approximate: false)
            }
        }

        // 4. Fallbacks.
        if let hit = validatedAnchor { return result(hit, approximate: !parsed.isExactPin) }
        if target == nil, businessName != nil {
            let named = businessHits.filter(matchesAnyName)
            if let local = named.first(where: { place in
                (ward.map { LinkLookup.matchesRoad($0, in: place) } ?? false)
                    || (city.map { LinkLookup.matchesCity($0, in: place) } ?? false)
            }) {
                return result(local, approximate: road != nil)
            }
            if road == nil, let first = named.first {
                return result(first, approximate: false)
            }
            if !named.isEmpty {
                let fallback = near.flatMap {
                    LinkLookup.pick(from: named, near: Coordinate($0.coordinate), tolerance: 50_000)
                } ?? (near == nil ? named.first : nil)
                if let fallback {
                    return result(fallback, approximate: true)
                }
            }
        }
        guard let coord = target else { return nil }

        let label = parsed.displayName
        let reverse = try? await OpenMapServices.reverseGeocode(coord)
        var reverseName = reverse?.name ?? ""
        if reverseName == String(localized: "Unnamed place") { reverseName = "" }
        let coordText = String(format: "%.5f, %.5f", coord.lat, coord.lon)
        let name = label ?? (reverseName.isEmpty ? String(localized: "Shared Location") : reverseName)
        let reverseDetail = reverse?.detail ?? ""
        let detail = parsed.displayAddress ?? (reverseDetail.isEmpty ? coordText : reverseDetail)
        return (OpenMapServices.Place(name: name, detail: detail, coordinate: coord), !parsed.isExactPin)
    }

    private func searchAppleBusiness(_ name: String, road: String?,
                                     biasCenter: Coordinate? = nil,
                                     biasRadius: CLLocationDistance = biasMeters) async -> [OpenMapServices.Place] {
        let searchRegion: MKCoordinateRegion? = if let biasCenter {
            MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: biasCenter.lat, longitude: biasCenter.lon),
                               latitudinalMeters: biasRadius, longitudinalMeters: biasRadius)
        } else {
            near.map { region(around: $0) }
        }
        func makeRequest(_ query: String) -> MKLocalSearch.Request {
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            request.resultTypes = [.pointOfInterest, .address]
            if let searchRegion { request.region = searchRegion }
            return request
        }
        if let road {
            async let withRoad = Self.appleSearch(makeRequest("\(name) \(road)"))
            async let bare = Self.appleSearch(makeRequest(name))
            let (roadResult, bareResult) = await (withRoad, bare)
            let roadPlaces = (try? roadResult.get()) ?? []
            let barePlaces = (try? bareResult.get()) ?? []
            return Self.mergeUnique(roadPlaces, with: barePlaces)
        }
        return (try? await Self.appleSearch(makeRequest(name)).get()) ?? []
    }

    private static func pickBusiness(from hits: [OpenMapServices.Place], name: String,
                                     target: Coordinate?, houseNumber: String?,
                                     road: String?, ward: String? = nil) -> OpenMapServices.Place? {
        let named = hits.filter { LinkLookup.matchesBusinessName(name, in: $0) }
        if let target {
            return LinkLookup.pick(from: named, near: target)
        }
        if let houseNumber, let hit = LinkLookup.pick(from: named, near: nil, houseNumber: houseNumber, road: road) {
            return hit
        }
        if let road, let hit = LinkLookup.pick(from: named, near: nil, road: road) {
            return hit
        }
        if road == nil {
            if let ward, let wardHit = named.first(where: { LinkLookup.matchesRoad(ward, in: $0) }) {
                return wardHit
            }
            return named.first
        }
        return nil
    }

    /// Apple Maps, Apple forward geocoder, and Photon hits for `text`.
    /// For house-number addresses (or when `includeAddressServices` is true), Apple's geocoder
    /// (which interpolates street numbers) and Photon run alongside MKLocalSearch.
    private func lookupPlaces(_ text: String, city: String? = nil,
                              biasCenter: Coordinate? = nil,
                              biasRadius: CLLocationDistance = biasMeters,
                              includeAddressServices: Bool = false) async -> [OpenMapServices.Place] {
        let searchRegion: MKCoordinateRegion? = if let biasCenter {
            MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: biasCenter.lat, longitude: biasCenter.lon),
                               latitudinalMeters: biasRadius, longitudinalMeters: biasRadius)
        } else {
            near.map { region(around: $0) }
        }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        request.resultTypes = [.address, .pointOfInterest]
        if let searchRegion { request.region = searchRegion }
        let bias = biasCenter ?? near.map { Coordinate($0.coordinate) }
        let withAddress = includeAddressServices || Self.startsWithHouseNumber(text)
        let geocodeQuery = city.map { "\(text), \($0)" } ?? text
        async let apple = Self.appleSearch(request)
        async let photon = withAddress ? Self.photonSearch(text, near: bias) : .success([])
        async let geocoded = withAddress ? Self.appleGeocode(geocodeQuery, region: searchRegion, bias: bias) : []
        let (appleResult, photonResult, geocodedPlaces) = await (apple, photon, geocoded)
        let applePlaces = (try? appleResult.get()) ?? []
        let photonPlaces = (try? photonResult.get()) ?? []
        return withAddress ? geocodedPlaces + photonPlaces + applePlaces : applePlaces + photonPlaces
    }

    /// Resolves a free-form destination string, house-number address, or map link to a single Place.
    func resolveBestPlace(for rawText: String) async -> OpenMapServices.Place? {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if MapLinkParser.parse(text) != nil {
            guard let parsed = await MapLinkParser.resolve(text) else { return nil }
            return await place(for: parsed)?.place
        }
        let hits = await lookupPlaces(ParsedMapLink.normalizedStreet(text))
        return hits.first
    }

    private static func appleSearch(_ request: MKLocalSearch.Request) async -> Result<[OpenMapServices.Place], Error> {
        do {
            let response = try await MKLocalSearch(request: request).start()
            return .success(response.mapItems.map(place(from:)))
        } catch let error as MKError where error.code == .placemarkNotFound {
            return .success([])
        } catch {
            return .failure(error)
        }
    }

    /// Forward-geocodes a structured house-number address via Apple Maps (`MKGeocodingRequest` on
    /// iOS 26+, `CLGeocoder` earlier), which resolves interpolated house numbers `MKLocalSearch` misses.
    private static func appleGeocode(_ text: String, region: MKCoordinateRegion?,
                                     bias: Coordinate?) async -> [OpenMapServices.Place] {
        if #available(iOS 26.0, *) {
            guard let request = MKGeocodingRequest(addressString: text) else { return [] }
            if let region { request.region = region }
            let items = (try? await request.mapItems) ?? []
            return items.map(place(from:))
        } else {
            let clRegion = bias.map {
                CLCircularRegion(center: CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon),
                                 radius: biasMeters, identifier: "search")
            }
            let placemarks = (try? await CLGeocoder().geocodeAddressString(text, in: clRegion)) ?? []
            return placemarks.compactMap { pm -> OpenMapServices.Place? in
                guard let loc = pm.location else { return nil }
                let street = [pm.subThoroughfare, pm.thoroughfare].compactMap { $0 }.joined(separator: " ")
                let name = !street.isEmpty ? street : (pm.name ?? String(localized: "Unnamed place"))
                let detail = [pm.subLocality, pm.locality, pm.administrativeArea]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
                return OpenMapServices.Place(name: name, detail: detail, coordinate: Coordinate(loc.coordinate))
            }
        }
    }

    private static func mergeUnique(_ primary: [OpenMapServices.Place],
                                    with secondary: [OpenMapServices.Place]) -> [OpenMapServices.Place] {
        var merged = primary
        for place in secondary {
            let dup = merged.contains {
                $0.name.caseInsensitiveCompare(place.name) == .orderedSame
                    && $0.coordinate.distance(to: place.coordinate) < 50
            }
            if !dup { merged.append(place) }
        }
        return merged
    }

    private static func photonSearch(_ text: String, near: Coordinate?) async -> Result<[OpenMapServices.Place], Error> {
        do {
            return .success(try await OpenMapServices.search(text, near: near))
        } catch {
            return .failure(error)
        }
    }

    /// Resolves a tapped suggestion to a place, or nil (with an alert) if that fails.
    func resolve(_ completion: MKLocalSearchCompletion) async -> OpenMapServices.Place? {
        searching = true
        defer { searching = false }
        let request = MKLocalSearch.Request(completion: completion)
        if let near { request.region = region(around: near) }
        do {
            let response = try await MKLocalSearch(request: request).start()
            if let item = response.mapItems.first { return Self.place(from: item) }
            errorMessage = String(localized: "Couldn't find this place.")
        } catch {
            errorMessage = Self.message(for: error)
        }
        return nil
    }

    private static func message(for error: Error) -> String {
        switch (error as? MKError)?.code {
        case .loadingThrottled: String(localized: "Too many searches in a row. Try again in a moment.")
        case .placemarkNotFound: String(localized: "Couldn't find this place.")
        default: error.localizedDescription
        }
    }

    // MARK: Map places

    /// Shows the card for a place tapped on the map: straight away with what the
    /// map knows, then with its address once Apple Maps returns the full place.
    func show(_ feature: MapFeature?) {
        lookup?.cancel()
        lookup = nil
        guard let feature else {
            if card?.isFromMapFeature == true { card = nil }
            return
        }
        reverseTask?.cancel()
        reverseTask = nil
        activeWebTask?.cancel()
        activeWebTask = nil
        card = PlaceDetails(feature: feature)
        let request = MKMapItemRequest(feature: feature)
        lookup = request
        Task {
            // On failure the card keeps the map's name and position, enough to route to.
            guard let item = try? await request.mapItem, selectedFeature == feature else { return }
            card = PlaceDetails(item: item, feature: feature)
        }
    }

    func dismissCard() {
        reverseTask?.cancel()
        reverseTask = nil
        activeWebTask?.cancel()
        activeWebTask = nil
        lookup?.cancel()
        lookup = nil
        selectedFeature = nil
        card = nil
    }

    /// Clears the search when a trip starts.
    func reset() {
        searchTask?.cancel()
        addressTask?.cancel()
        reverseTask?.cancel()
        reverseTask = nil
        searching = false
        query = ""
        detectedMapInput = nil
        results = []
        addressResults = []
        lastSearch = nil
        dismissCard()
    }

    // MARK: Map items

    static func place(from item: MKMapItem) -> OpenMapServices.Place {
        var name = item.name ?? String(localized: "Unnamed place")
        var address = item.shortAddress ?? ""
        if LinkLookup.houseNumber(in: name) == nil,
           let first = address.split(separator: ",", maxSplits: 1).first.map({ $0.trimmingCharacters(in: .whitespaces) }),
           LinkLookup.houseNumber(in: first) != nil,
           first.range(of: name, options: .caseInsensitive) != nil {
            name = first
        }
        if address == name { address = "" }
        return OpenMapServices.Place(name: name, detail: address, coordinate: Coordinate(item.coordinate))
    }
}

extension SearchModel: MKLocalSearchCompleterDelegate {
    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        MainActor.assumeIsolated {
            // A late answer after the query was cleared or replaced by a map link would be stale.
            suggestions = (trimmedQuery.isEmpty || detectedMapInput != nil) ? [] : completer.results
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        // Keep the last suggestions: failures while typing (often MKError.loadingThrottled
        // when typing fast) clear up on the next keystroke, and Search still reports errors.
    }
}

/// What the place card shows for a place tapped on the map or opened from a link.
struct PlaceDetails {
    let id = UUID()
    var name: String
    var category: String?
    var address: String?
    var coordinate: CLLocationCoordinate2D
    /// Apple Maps' own icon and colour for the place, as drawn on the map.
    var image: Image?
    var imageBackground: Color?
    var isFromMapFeature = false

    init(feature: MapFeature) {
        name = feature.title ?? String(localized: "Unnamed place")
        category = feature.pointOfInterestCategory.flatMap(PlaceCategory.name)
        coordinate = feature.coordinate
        image = feature.image
        imageBackground = feature.backgroundColor
        isFromMapFeature = true
    }

    init(item: MKMapItem, feature: MapFeature) {
        self.init(feature: feature)
        if let itemName = item.name { name = itemName }
        if let c = item.pointOfInterestCategory.flatMap(PlaceCategory.name) { category = c }
        address = item.fullAddress
        coordinate = item.coordinate
    }

    init(name: String, category: String? = nil, address: String? = nil,
         coordinate: CLLocationCoordinate2D,
         image: Image? = Image(systemName: "mappin"), imageBackground: Color? = .red) {
        self.name = name
        self.category = category
        self.address = address
        self.coordinate = coordinate
        self.image = image
        self.imageBackground = imageBackground
        self.isFromMapFeature = false
    }

    var place: OpenMapServices.Place {
        OpenMapServices.Place(name: name, detail: address ?? "", coordinate: Coordinate(coordinate))
    }
}

fileprivate extension MKMapItem {
    /// `placemark` is deprecated on iOS 26 in favour of `location` and `address`.
    var coordinate: CLLocationCoordinate2D {
        if #available(iOS 26.0, *) { location.coordinate } else { placemark.coordinate }
    }

    var fullAddress: String? {
        if #available(iOS 26.0, *) { address?.fullAddress } else { placemark.title }
    }

    var shortAddress: String? {
        if #available(iOS 26.0, *) {
            address?.shortAddress ?? address?.fullAddress
        } else {
            placemark.title
        }
    }
}

fileprivate extension Coordinate {
    init(_ c: CLLocationCoordinate2D) {
        self.init(lat: c.latitude, lon: c.longitude)
    }
}
