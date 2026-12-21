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
    private var lookup: MKMapItemRequest?

    /// Radius of the area results are biased to.
    private static let biasMeters: CLLocationDistance = 50_000

    override init() {
        super.init()
        completer.delegate = self
        // Addresses and places only: each suggestion then resolves to a single place.
        completer.resultTypes = [.address, .pointOfInterest]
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
        completer.queryFragment = text
        guard Self.startsWithHouseNumber(text) else {
            addressResults = []
            return
        }
        // Photon is a shared free service: wait for a pause in typing.
        let bias = near.map { Coordinate($0.coordinate) }
        addressTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            let places = try? await OpenMapServices.search(text, near: bias)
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
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        request.resultTypes = [.address, .pointOfInterest]
        if let near { request.region = region(around: near) }
        let bias = near.map { Coordinate($0.coordinate) }
        let withPhoton = Self.startsWithHouseNumber(text)
        searchTask = Task {
            async let apple = Self.appleSearch(request)
            async let photon = withPhoton ? Self.photonSearch(text, near: bias) : .success([])
            let (appleResult, photonResult) = await (apple, photon)
            // Also nothing for a query that changed meanwhile: no stale places, no alert.
            guard !Task.isCancelled, text == trimmedQuery else { return }
            searching = false
            results = (try? appleResult.get()) ?? []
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
        resolvingLink = true
        defer { resolvingLink = false }

        guard let parsed = await MapLinkParser.resolve(rawInput) else {
            errorMessage = String(localized: "Couldn't read a location from this link.")
            return nil
        }
        guard let found = await place(for: parsed) else {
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

    /// Turns a parsed link into a place. In order:
    ///  1. the street, then the business name, looked up in Apple Maps and Photon. When the link
    ///     also has coordinates, a hit only counts if it lies within `LinkLookup.toleranceMeters`
    ///     of them: otherwise those services have the wrong place, or not this one.
    ///  2. the link's own coordinates, named from the link's label, else the reverse-geocoded
    ///     name, else "Shared Location" (the coordinates go in the detail line).
    ///  3. nothing, for a link with neither coordinates nor a findable name.
    private func place(for parsed: ParsedMapLink) async -> (place: OpenMapServices.Place, approximate: Bool)? {
        let target = parsed.coordinate
        func result(_ hit: OpenMapServices.Place) -> (place: OpenMapServices.Place, approximate: Bool) {
            // The sender's pin is more exact than the hit's street-level point.
            let coordinate = (parsed.isExactPin ? target : nil) ?? hit.coordinate
            // Show the sender's name and address: Apple Maps / OSM know the street or alley but
            // often lack the house number, which the hit's own name would drop.
            return (OpenMapServices.Place(name: parsed.displayName ?? hit.name,
                                          detail: parsed.displayAddress ?? hit.detail,
                                          coordinate: coordinate),
                    target != nil && !parsed.isExactPin)
        }
        // A hit carrying the house number ends the search. One for just the street or alley is
        // kept as a last resort, so a later query (the business name) can still find the exact place.
        var streetOnly: OpenMapServices.Place?
        for text in parsed.lookupQueries {
            let hits = await lookupPlaces(text)
            let number = LinkLookup.houseNumber(in: text)
            if let hit = LinkLookup.pick(from: hits, near: target, houseNumber: number) { return result(hit) }
            if number != nil, streetOnly == nil { streetOnly = LinkLookup.pick(from: hits, near: target) }
        }
        if let hit = streetOnly { return result(hit) }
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

    /// Apple Maps and Photon hits for `text`, Photon first for a house-number address.
    private func lookupPlaces(_ text: String) async -> [OpenMapServices.Place] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        request.resultTypes = [.address, .pointOfInterest]
        if let near { request.region = region(around: near) }
        let bias = near.map { Coordinate($0.coordinate) }
        let withPhoton = Self.startsWithHouseNumber(text)
        async let apple = Self.appleSearch(request)
        async let photon = withPhoton ? Self.photonSearch(text, near: bias) : .success([])
        let (appleResult, photonResult) = await (apple, photon)
        let applePlaces = (try? appleResult.get()) ?? []
        let photonPlaces = (try? photonResult.get()) ?? []
        return withPhoton ? photonPlaces + applePlaces : applePlaces + photonPlaces
    }

    /// Resolves a free-form destination string, house-number address, or map link to a single Place.
    func resolveBestPlace(for rawText: String) async -> OpenMapServices.Place? {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if MapLinkParser.parse(text) != nil {
            guard let parsed = await MapLinkParser.resolve(text) else { return nil }
            return await place(for: parsed)?.place
        }
        let hits = await lookupPlaces(text)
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
        let name = item.name ?? String(localized: "Unnamed place")
        var address = item.shortAddress ?? ""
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
