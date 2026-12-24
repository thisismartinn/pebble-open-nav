import Foundation

/// Result of parsing a Google Maps, Apple Maps, OpenStreetMap, `geo:` URI,
/// or raw coordinate string.
public struct ParsedMapLink: Equatable, Sendable {
    public let coordinate: Coordinate?
    /// True when the coordinate represents a place pin (`!3d!4d`, `q=`, `ll=`,
    /// `mlat/mlon`, `geo:`, or raw coordinates); false when it only came from a
    /// map viewport (`@lat,lon` or OSM `#map=`).
    public let isExactPin: Bool
    public let label: String?
    /// Non-nil when a short link needs HTTP redirect resolution first.
    public let shortURL: URL?
    /// The resolved non-shortener map URL (e.g. `https://maps.google.com?q=...&ftid=...`), if available.
    public let resolvedURL: URL?
    /// The lines of shared text around the link, e.g. ["Phở Thìn", "13 P. Lò Đúc, Hai Bà Trưng, Hà Nội"].
    public let textLines: [String]

    public init(coordinate: Coordinate?, isExactPin: Bool, label: String? = nil, shortURL: URL? = nil,
                resolvedURL: URL? = nil, textLines: [String] = []) {
        self.coordinate = coordinate
        self.isExactPin = isExactPin
        self.label = label
        self.shortURL = shortURL
        self.resolvedURL = resolvedURL
        self.textLines = textLines
    }

    func withTextLines(_ lines: [String]) -> ParsedMapLink {
        ParsedMapLink(coordinate: coordinate, isExactPin: isExactPin, label: label, shortURL: shortURL,
                      resolvedURL: resolvedURL, textLines: lines)
    }

    /// The business name and the address the link's text gives, either of which may be missing.
    var nameAndAddress: (name: String?, address: String?) {
        if let addrIdx = textLines.firstIndex(where: Self.looksLikeAddress) {
            if addrIdx > 0 {
                return (textLines[addrIdx - 1], textLines[addrIdx])
            }
            return Self.splitCombined(textLines[0])
        }
        // No address line in surrounding text: prefer a URL-derived label (e.g. from a
        // resolved short link) over casual chat text like "Tối nay ra đây nhé".
        let joinedText = textLines.joined(separator: " ")
        if let label, !(textLines.count >= 2 && label == joinedText) {
            return Self.splitCombined(label)
        }
        if let lastLine = textLines.last {
            return Self.splitCombined(lastLine)
        }
        return (nil, nil)
    }

    /// What to show for the place: the sender's own words, which keep the house number that
    /// Apple Maps / OSM hits often lack. The business name, else the street with its number.
    public var displayName: String? {
        let (name, address) = nameAndAddress
        let shown = name ?? address.map { Self.normalizedStreet(Self.streetPart($0)) }
        return shown?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }

    /// The full address from the link's text, as Google wrote it.
    public var displayAddress: String? {
        nameAndAddress.address?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }

    /// The business name from the link's text, if separate from the address.
    public var businessName: String? {
        nameAndAddress.name?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }

    /// Shortened business name before subtitles/branch tags Google adds (e.g.
    /// `"Memoria Caffè & Bistro"` → `"Memoria Caffè"`, `"Veggie Castle - Buffet Chay"` → `"Veggie Castle"`),
    /// or with a leading Vietnamese house-number prefix removed (`"số nhà 101 Coffe Lá"` → `"Coffe Lá"`).
    public var shortBusinessName: String? {
        guard let name = businessName else { return nil }
        let separators = [" - ", " – ", " — ", " | ", " & ", " ("]
        if let earliest = separators.compactMap({ name.range(of: $0)?.lowerBound }).min() {
            let prefix = name[..<earliest].trimmingCharacters(in: .whitespacesAndNewlines)
            if prefix.count >= 4, prefix != name { return prefix }
        }
        let stripped = name
            .replacingOccurrences(of: #"^(?:số\s+nhà|so\s+nha|số|so)\s+\d+[\p{L}]?(?:/\d+[\p{L}]?)*\s+"#,
                                  with: "",
                                  options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard stripped.count >= 4, stripped != name else { return nil }
        return stripped
    }

    /// True for apartment/collective housing block or floor codes (`"C4"`, `"A6"`, `"CT1"`,
    /// `"HH2B"`, `"S2.05"`, `"Nhà C4"`, `"Tòa S2.05"`, `"Tầng 2"`, `"Block B"`), excluding
    /// Vietnamese highway codes (`QL1A`, `TL10`, `ĐT743`).
    private static func isBlockOrUnitCode(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.range(
            of: #"^(?:nhà|nha|tòa|toa|tòa\s+nhà|toa\s+nha|block|tầng|tang|lô|lo|phòng|phong|kiot|ki-ốt|ki\s+ốt)\s+[a-z0-9.\-]+$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return true
        }
        if trimmed.range(
            of: #"^(?!(?:ql|tl|dt|đt)\d)[a-z]{1,3}\d+(?:[.\-]?[a-z0-9]+)?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return true
        }
        return false
    }

    /// True when a normalized street segment only names an apartment/unit/block (`"107 C4"`,
    /// `"P107 C4"`, `"107 Nhà C4"`, `"Tầng 2"`) with no actual road name.
    private static func isUnitOrBlockOnly(_ normalized: String) -> Bool {
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if isBlockOrUnitCode(trimmed) { return true }
        if LinkLookup.houseNumber(in: trimmed) != nil {
            let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.count == 2, isBlockOrUnitCode(parts[1]) {
                return true
            }
        }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        if tokens.count == 2, isBlockOrUnitCode(tokens[0]), isBlockOrUnitCode(tokens[1]) {
            return true
        }
        return false
    }

    /// The normalized street part of the address (e.g. `"47/84 Ngọc Khánh"`), skipping
    /// unit/block-only prefixes like `"107 C4"` or `"Tầng 2"` when a complex or street follows.
    public var normalizedAddressStreet: String? {
        guard let address = nameAndAddress.address else { return nil }
        let first = Self.normalizedStreet(Self.streetPart(address))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !first.isEmpty else { return nil }
        if Self.isUnitOrBlockOnly(first) {
            let parts = trimmedAddressParts
            // When a housing complex / street follows the unit+block before ward & city
            // (e.g. "107 C4, Khu tập thể Bắc Thành Công, Giảng Võ, Hà Nội"), use that part.
            guard parts.count >= 4 else { return nil }
            let next = Self.normalizedStreet(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            return next.isEmpty || Self.isUnitOrBlockOnly(next) ? nil : next
        }
        return first
    }

    /// The bare road name without house/alley numbers or generic street prefixes (except when
    /// dropping `"Phố"` / `"Đường"` would leave a single word like `"Huế"` from `"Phố Huế"`).
    public var roadName: String? {
        guard let street = normalizedAddressStreet else { return nil }
        var remainder: String?
        if LinkLookup.houseNumber(in: street) != nil {
            let parts = street.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.count == 2 { remainder = parts[1] }
        } else {
            let ns = street as NSString
            let range = NSRange(location: 0, length: ns.length)
            if let m = Self.ngachNgoOnlyRegex.firstMatch(in: street, range: range),
               m.range(at: 3).location != NSNotFound {
                remainder = ns.substring(with: m.range(at: 3))
            } else if let m = Self.ngoNgachOnlyRegex.firstMatch(in: street, range: range),
                      m.range(at: 3).location != NSNotFound {
                remainder = ns.substring(with: m.range(at: 3))
            } else if let m = Self.alleyOnlyRegex.firstMatch(in: street, range: range),
                      m.range(at: 3).location != NSNotFound {
                remainder = ns.substring(with: m.range(at: 3))
            }
        }
        guard var road = remainder?.trimmingCharacters(in: .whitespacesAndNewlines), !road.isEmpty else {
            return nil
        }
        // Defensively strip any leading alley tokens left over (e.g. if an upstream regex didn't match).
        let leadingAlley = #"^(?:ngách|ngach|ngh\.?|ngõ|ngo|ng\.?|hẻm|hem)\s+\d+[\p{L}]?(?:/\d+[\p{L}]?)*\s*"#
        while let r = road.range(of: leadingAlley, options: [.regularExpression, .caseInsensitive]) {
            road = String(road[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        road = road.replacingOccurrences(of: #"^(?:P\.|Đ\.)\s*"#, with: "",
                                         options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = road.range(of: #"^(?:phố|đường|pho|duong)\s+"#, options: [.regularExpression, .caseInsensitive]) {
            let stripped = road[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if stripped.split(whereSeparator: \.isWhitespace).count >= 2 {
                road = stripped
            }
        }
        if Self.isBlockOrUnitCode(road) { return nil }
        return road.nonEmpty
    }

    /// Alley-level fallback query for slash house numbers (`"47/84 Ngọc Khánh"` → `"Ngõ 84 Ngọc Khánh"`)
    /// and nested alleys (`"Ngách 3 Ngõ 84 Ngọc Khánh"` → `"Ngõ 84 Ngọc Khánh"`).
    public var alleyQuery: String? {
        guard let street = normalizedAddressStreet else { return nil }
        if let number = LinkLookup.houseNumber(in: street),
           number.contains("/"),
           let alley = number.split(separator: "/").last {
            let parts = street.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            let road = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !road.isEmpty else { return nil }
            return "Ngõ \(alley) \(road)"
        }
        let ns = street as NSString
        let range = NSRange(location: 0, length: ns.length)
        if let m = Self.ngachNgoOnlyRegex.firstMatch(in: street, range: range) {
            let ngo = ns.substring(with: m.range(at: 2))
            let road = m.range(at: 3).location == NSNotFound ? "" : ns.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !road.isEmpty else { return nil }
            return "Ngõ \(ngo) \(road)"
        }
        if let m = Self.ngoNgachOnlyRegex.firstMatch(in: street, range: range) {
            let ngo = ns.substring(with: m.range(at: 1))
            let road = m.range(at: 3).location == NSNotFound ? "" : ns.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !road.isEmpty else { return nil }
            return "Ngõ \(ngo) \(road)"
        }
        return nil
    }

    /// Cleaned comma-separated address parts after removing trailing country names and numeric postal codes.
    private var trimmedAddressParts: [String] {
        guard let address = nameAndAddress.address else { return [] }
        var parts = address.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let trailingCountries: Set<String> = ["vietnam", "việt nam", "viet nam"]
        while let last = parts.last,
              trailingCountries.contains(last.lowercased()) || last.allSatisfy(\.isNumber) {
            parts.removeLast()
        }
        return parts
    }

    /// The ward/district just before the city (e.g. `"Giảng Võ"` from `"..., Giảng Võ, Hà Nội"`),
    /// matching English-locale Apple Maps `shortAddress` values that omit the city name.
    public var addressWard: String? {
        let parts = trimmedAddressParts
        guard parts.count >= 3 else { return nil }
        var ward = parts[parts.count - 2]
            .replacingOccurrences(of: #"\s+\d{4,6}$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        if let range = ward.range(of: #"^(?:phường|quận|phuong|quan)\s+"#, options: [.regularExpression, .caseInsensitive]) {
            let stripped = ward[range.upperBound...].trimmingCharacters(in: .whitespaces)
            if stripped.split(whereSeparator: \.isWhitespace).count >= 2 {
                ward = stripped
            }
        }
        return ward.nonEmpty
    }

    /// The city/province from the full address (e.g. "Hà Nội"), dropping trailing country names
    /// and postal codes, to help Apple's geocoder disambiguate a bare street query.
    public var addressCity: String? {
        let parts = trimmedAddressParts
        guard parts.count >= 2, let rawCity = parts.last else { return nil }
        let city = rawCity
            .replacingOccurrences(of: #"\s+\d{4,6}$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return city.nonEmpty
    }

    /// What to search Photon / Apple Maps for, best first: the street (with house number)
    /// from the address, then the business name. Never the whole shared text, which
    /// those services match badly: "Phở Thìn, 13 P. Lò Đúc, Phạm Đình Hổ, Hai Bà Trưng, Hà Nội".
    public var lookupQueries: [String] {
        let (name, _) = nameAndAddress
        var queries: [String] = []
        for candidate in [normalizedAddressStreet, name] {
            guard let c = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty,
                  !queries.contains(where: { $0.caseInsensitiveCompare(c) == .orderedSame }) else { continue }
            queries.append(c)
        }
        return queries
    }

    /// Short links redirect to `?q=Sẻ Café, 22 Ng. 279 P. Giảng Võ, Ô Chợ Dừa, Hà Nội`: a name and
    /// then the address in one string, with no coordinates anywhere. Split it back apart.
    /// Checking for a leading house-number/alley address (rather than any digit) preserves
    /// numbered business names ("7-Eleven", "Cộng 1989") and avoids splitting on HCMC wards
    /// like "Phường 7, Quận 3", while still splitting `"số nhà 101 Coffe Lá, ngách 3 Ng. 84..."`.
    static func splitCombined(_ text: String) -> (name: String?, address: String?) {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count >= 2, startsWithAddress(parts[1]), !isBareHouseOrAlley(parts[0]) {
            return (parts[0], parts.dropFirst().joined(separator: ", "))
        }
        return looksLikeAddress(text) ? (nil, text) : (text, nil)
    }

    /// True when `part` begins with an alley (`ngách`, `ngõ`, `hẻm`, etc.).
    private static func startsWithAlley(_ part: String) -> Bool {
        let trimmed = part.trimmingCharacters(in: .whitespaces)
        let ns = trimmed as NSString
        let range = NSRange(location: 0, length: ns.length)
        return ngachNgoOnlyRegex.firstMatch(in: trimmed, range: range) != nil
            || ngoNgachOnlyRegex.firstMatch(in: trimmed, range: range) != nil
            || alleyOnlyRegex.firstMatch(in: trimmed, range: range) != nil
    }

    /// True when `part` is only a house number or bare alley (`"22"`, `"Số 22"`, `"Kiot 5"`, `"120-A6"`, `"Ngách 3"`).
    private static func isBareHouseOrAlley(_ part: String) -> Bool {
        let trimmed = part.trimmingCharacters(in: .whitespaces)
        return trimmed.range(of: #"^(?:(?:số\s+nhà|so\s+nha|số|so|kiot|ki-ốt|ki\s+ốt|ki-ot|ki\s+ot|quầy|quay|lô|lo|ngách|ngach|ngh\.?|ngõ|ngo|ng\.?|hẻm|hem)\s+)?\d+[\p{L}]?(?:[-/][\p{L}]?\d+[\p{L}]?)*$"#,
                             options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// True when `part` begins with a house number ("13 P. Lò Đúc", "120-A6 P. Trần Huy Liệu",
    /// "Kiot 5 Ng. 409 P. Kim Mã", "P. Kim Mã/4 Ngõ 371 - Kim Mã") or alley ("Ngõ 279 Giảng Võ").
    private static func startsWithAddress(_ part: String) -> Bool {
        if LinkLookup.houseNumber(in: normalizedStreet(part)) != nil { return true }
        return startsWithAlley(part)
    }

    /// Starts with a house number or alley, has a comma-separated address segment, or has 3+ comma-separated parts.
    static func looksLikeAddress(_ text: String) -> Bool {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = parts.first else { return false }
        if parts.count >= 3 { return true }
        if startsWithAddress(first) { return true }
        return parts.count >= 2 && startsWithAddress(parts[1])
    }

    private static let alleyRegex = try! NSRegularExpression(
        pattern: #"^(\d+[\p{L}]?(?:/\d+[\p{L}]?)*)\s+(?:(?:ngách|ngach|ngh\.?)\s+(\d+[\p{L}]?(?:/\d+[\p{L}]?)*)\s+)?(?:ngõ|ngo|ng\.?|hẻm|hem)\s+(\d+[\p{L}]?(?:/\d+[\p{L}]?)*)\s*(.*)$"#,
        options: [.caseInsensitive]
    )
    /// Reversed alley order written in casual messages: "22 ngõ 279 ngách 5 Giảng Võ".
    private static let reversedAlleyRegex = try! NSRegularExpression(
        pattern: #"^(\d+[\p{L}]?(?:/\d+[\p{L}]?)*)\s+(?:ngõ|ngo|ng\.?|hẻm|hem)\s+(\d+[\p{L}]?(?:/\d+[\p{L}]?)*)\s+(?:ngách|ngach|ngh\.?)\s+(\d+[\p{L}]?(?:/\d+[\p{L}]?)*)\s*(.*)$"#,
        options: [.caseInsensitive]
    )
    /// Alley-only nested form: "ngách 3 Ng. 84 P. Ngọc Khánh".
    private static let ngachNgoOnlyRegex = try! NSRegularExpression(
        pattern: #"^(?:ngách|ngach|ngh\.?)\s+(\d+[\p{L}]?)\s+(?:ngõ|ngo|ng\.?|hẻm|hem)\s+(\d+[\p{L}]?)\s*(.*)$"#,
        options: [.caseInsensitive]
    )
    /// Reversed alley-only nested form: "Ngõ 84 Ngách 3 P. Ngọc Khánh".
    private static let ngoNgachOnlyRegex = try! NSRegularExpression(
        pattern: #"^(?:ngõ|ngo|ng\.?|hẻm|hem)\s+(\d+[\p{L}]?)\s+(?:ngách|ngach|ngh\.?)\s+(\d+[\p{L}]?)\s*(.*)$"#,
        options: [.caseInsensitive]
    )
    /// Alley without a house number: "Ngõ 279 P. Giảng Võ" or "Ngách 3 P. Ngọc Khánh".
    private static let alleyOnlyRegex = try! NSRegularExpression(
        pattern: #"^(ngách|ngach|ngh\.?|ngõ|ngo|ng\.?|hẻm|hem)\s+(\d+[\p{L}]?(?:/\d+[\p{L}]?)*)\s*(.*)$"#,
        options: [.caseInsensitive]
    )
    /// Road-prefixed slash form Google sometimes outputs: `"P. Kim Mã/4 Ngõ 371 - Kim Mã"` or `"P. Kim Mã/4 Ngõ 371"`.
    private static let leadingPrefixedRoadSlashRegex = try! NSRegularExpression(
        pattern: #"^(?:P\.|Đ\.|Phố|Đường|Pho|Duong)\s+([^/\d,]+?)\s*/\s*(\d+.*)$"#,
        options: [.caseInsensitive]
    )
    /// Bare road before slash + alley: `"Kim Mã/4 Ngõ 371 - Kim Mã"`.
    private static let leadingRoadAlleySlashRegex = try! NSRegularExpression(
        pattern: #"^([^/\d,]+?)\s*/\s*(\d+[\p{L}]?(?:[-/][\p{L}]?\d+[\p{L}]?)*\s+(?:ngách|ngach|ngh\.?|ngõ|ngo|ng\.?|hẻm|hem)\b.*)$"#,
        options: [.caseInsensitive]
    )

    /// Street text as Apple Maps and Photon expect it. Alleys are written "22/279" (house 22 in
    /// ngõ 279), not Google's "22 Ng. 279 P. Giảng Võ" → "22/279 Giảng Võ"; house 22, ngách 5,
    /// ngõ 279 → "22/5/279". Optional leading "Số "/"Kiot " and Google's "P." / "Đ." road abbreviation
    /// go too: "13 P. Lò Đúc" → "13 Lò Đúc". Full words (Phố, Đường) stay: "Phố Huế" is the street's name.
    public static func normalizedStreet(_ street: String) -> String {
        func withoutPrefix(_ road: String) -> String {
            road.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"^[-–—]\s*"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"^(?:P\.|Đ\.)\s*"#, with: "",
                                      options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: .whitespaces)
        }
        let trimmedStreet = street.trimmingCharacters(in: .whitespaces)
        let trimmedNS = trimmedStreet as NSString
        let trimmedRange = NSRange(location: 0, length: trimmedNS.length)
        if let m = leadingPrefixedRoadSlashRegex.firstMatch(in: trimmedStreet, range: trimmedRange)
            ?? leadingRoadAlleySlashRegex.firstMatch(in: trimmedStreet, range: trimmedRange) {
            let prefixRoad = withoutPrefix(trimmedNS.substring(with: m.range(at: 1)))
            let rest = trimmedNS.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces)
            let normalizedRest = normalizedStreet(rest)
            if !prefixRoad.isEmpty, LinkLookup.houseNumber(in: normalizedRest) == nil {
                return "\(normalizedRest) \(prefixRoad)"
            }
            return normalizedRest
        }
        let cleaned = trimmedStreet
            .replacingOccurrences(of: #"^(?:số\s+nhà|so\s+nha|số|so|kiot|ki-ốt|ki\s+ốt|ki-ot|ki\s+ot|quầy|quay|lô|lo)\s+(?=\d)"#,
                                  with: "",
                                  options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
        let ns = cleaned as NSString
        let range = NSRange(location: 0, length: ns.length)
        if let m = reversedAlleyRegex.firstMatch(in: cleaned, range: range) {
            func group(_ i: Int) -> String {
                m.range(at: i).location == NSNotFound ? "" : ns.substring(with: m.range(at: i))
            }
            let number = [group(1), group(3), group(2)].filter { !$0.isEmpty }.joined(separator: "/")
            let road = withoutPrefix(group(4))
            return road.isEmpty ? number : "\(number) \(road)"
        }
        if let m = alleyRegex.firstMatch(in: cleaned, range: range) {
            func group(_ i: Int) -> String {
                m.range(at: i).location == NSNotFound ? "" : ns.substring(with: m.range(at: i))
            }
            let number = [group(1), group(2), group(3)].filter { !$0.isEmpty }.joined(separator: "/")
            let road = withoutPrefix(group(4))
            return road.isEmpty ? number : "\(number) \(road)"
        }
        if let m = ngachNgoOnlyRegex.firstMatch(in: cleaned, range: range) {
            let ngach = ns.substring(with: m.range(at: 1))
            let ngo = ns.substring(with: m.range(at: 2))
            let road = withoutPrefix(m.range(at: 3).location == NSNotFound ? "" : ns.substring(with: m.range(at: 3)))
            let prefix = "Ngách \(ngach) Ngõ \(ngo)"
            return road.isEmpty ? prefix : "\(prefix) \(road)"
        }
        if let m = ngoNgachOnlyRegex.firstMatch(in: cleaned, range: range) {
            let ngo = ns.substring(with: m.range(at: 1))
            let ngach = ns.substring(with: m.range(at: 2))
            let road = withoutPrefix(m.range(at: 3).location == NSNotFound ? "" : ns.substring(with: m.range(at: 3)))
            let prefix = "Ngách \(ngach) Ngõ \(ngo)"
            return road.isEmpty ? prefix : "\(prefix) \(road)"
        }
        if let m = alleyOnlyRegex.firstMatch(in: cleaned, range: range) {
            let rawKind = ns.substring(with: m.range(at: 1))
            let lowerKind = rawKind.lowercased()
            let kind: String = if lowerKind == "ngh" || lowerKind == "ngh." || lowerKind == "ngach" || lowerKind == "ngách" {
                "Ngách"
            } else {
                rawKind
            }
            let alley = ns.substring(with: m.range(at: 2))
            let road = withoutPrefix(ns.substring(with: m.range(at: 3)))
            return road.isEmpty ? "\(kind) \(alley)" : "\(kind) \(alley) \(road)"
        }
        // "13 P. Lò Đúc" / "120-A6 P. Trần Huy Liệu": the number, then the road without its prefix.
        let parts = cleaned.split(separator: " ", maxSplits: 1).map(String.init)
        if parts.count == 2, parts[0].first?.isNumber == true {
            let road = withoutPrefix(parts[1])
            return road.isEmpty ? cleaned : "\(parts[0]) \(road)"
        }
        return withoutPrefix(cleaned)
    }

    /// "13 P. Lò Đúc, Phạm Đình Hổ, Hà Nội" → "13 P. Lò Đúc".
    static func streetPart(_ address: String) -> String {
        address.split(separator: ",", maxSplits: 1).first.map { String($0) } ?? address
    }
}

/// Which search hit to trust for a link.
public enum LinkLookup {
    /// A hit this close to the link's own coordinates is the same place; further, and
    /// Apple Maps / OSM matched something else, so the coordinates win.
    public static let toleranceMeters = 200.0

    /// The hit nearest `target` within `tolerance`, or the first hit when there is no target.
    /// With a `houseNumber`, only hits that carry it count: a hit for just the street or alley
    /// is not this address. With a `road`, only hits whose name or address carry that road name count.
    public static func pick(from places: [OpenMapServices.Place], near target: Coordinate?,
                            houseNumber: String? = nil,
                            road: String? = nil,
                            tolerance: Double = toleranceMeters) -> OpenMapServices.Place? {
        var candidates = places
        if let houseNumber {
            candidates = candidates.filter { carries(houseNumber, in: $0) }
        }
        if let road {
            candidates = candidates.filter { matchesRoad(road, in: $0) }
        }
        guard let target else { return candidates.first }
        return candidates
            .map { ($0, $0.coordinate.distance(to: target)) }
            .filter { $0.1 <= tolerance }
            .min { $0.1 < $1.1 }?.0
    }

    /// "22/279" from "22/279 Giảng Võ"; nil when the query doesn't start with a house number.
    public static func houseNumber(in query: String) -> String? {
        guard let m = numberRegex.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
              let r = Range(m.range(at: 1), in: query) else { return nil }
        return String(query[r])
    }

    private static let numberRegex = try! NSRegularExpression(
        pattern: #"^(\d+[\p{L}]?(?:[-/][\p{L}]?\d+[\p{L}]?)*)\s+\S"#
    )

    /// Lowercase, fold Vietnamese `đ` → `d` (which `.diacriticInsensitive` does not), and strip diacritics.
    private static func folded(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "đ", with: "d")
            .folding(options: .diacriticInsensitive, locale: nil)
    }

    /// Unique ASCII-alphanumeric tokens from `folded(text)` in original order.
    private static func foldedTokens(_ text: String) -> [String] {
        let f = folded(text)
        var result: [String] = []
        var seen: Set<String> = []
        let parts = f.unicodeScalars.split { scalar in
            !((scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9"))
        }
        for part in parts {
            let token = String(String.UnicodeScalarView(part))
            if !token.isEmpty, seen.insert(token).inserted {
                result.append(token)
            }
        }
        return result
    }

    /// Whether `place`'s name or detail mentions `road` as a whole phrase (diacritic- and `đ`-insensitive).
    public static func matchesRoad(_ road: String, in place: OpenMapServices.Place) -> Bool {
        let needle = folded(road)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return false }
        let haystack = folded(place.name + " " + place.detail)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let pattern = "(?<![a-z0-9])" + NSRegularExpression.escapedPattern(for: needle) + "(?![a-z0-9])"
        return haystack.range(of: pattern, options: .regularExpression) != nil
    }

    /// Whether `place` matches `city`, allowing collapsed spellings like `"Hà Nội"` ↔ `"Hanoi"`.
    public static func matchesCity(_ city: String, in place: OpenMapServices.Place) -> Bool {
        if matchesRoad(city, in: place) { return true }
        let compactNeedle = folded(city).replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
        guard compactNeedle.count >= 4 else { return false }
        let compactHaystack = folded(place.name + " " + place.detail)
            .replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
        return compactHaystack.contains(compactNeedle)
    }

    private static let genericBusinessWords: Set<String> = [
        "cafe", "caffe", "coffe", "coffee", "tea", "bistro", "bar", "pub", "shop", "store",
        "restaurant", "kitchen", "bakery", "hotel", "spa", "salon", "clinic", "studio",
        "quan", "tiem", "nha", "hang", "pho", "bun", "com", "tra", "ca", "phe", "the",
        "and", "va", "co", "so", "cs", "cs1", "cs2", "cs3", "chi", "nhanh",
    ]

    /// Whether `place.name` matches the distinctive tokens of `businessName`.
    public static func matchesBusinessName(_ businessName: String, in place: OpenMapServices.Place) -> Bool {
        let queryTokens = foldedTokens(businessName)
        guard !queryTokens.isEmpty else { return false }
        let hitTokens = Set(foldedTokens(place.name))
        let distinctive = queryTokens.filter { !genericBusinessWords.contains($0) }
        let required = distinctive.isEmpty ? queryTokens : distinctive
        let matched = required.filter { hitTokens.contains($0) }.count
        let needed = required.count <= 2 ? required.count : max(2, (required.count + 1) / 2)
        return matched >= needed
    }

    private static let genericAnchorPrefixes: Set<String> = [
        "khu", "tap", "the", "toa", "nha", "chung", "cu",
    ]

    /// Picks a verified hit for an unnumbered place/complex/road query (`road == nil`),
    /// rejecting generic city- or ward-only geocoder fallbacks such as `"Hà Nội"` or
    /// `"Cổ Nhuế 1"` for `"Hanhud Cổ Nhuế 1, Nghĩa Đô, Hà Nội"`.
    public static func pickNamedAnchor(
        from places: [OpenMapServices.Place],
        query: String,
        near target: Coordinate?,
        ward: String? = nil,
        tolerance: Double = toleranceMeters
    ) -> OpenMapServices.Place? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let strippedStreetPrefix: String? = {
            guard let r = trimmed.range(of: #"^(?:phố|đường|pho|duong|p\.|đ\.)\s+"#,
                                        options: [.regularExpression, .caseInsensitive]) else { return nil }
            let rest = trimmed[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            return rest.split(whereSeparator: \.isWhitespace).count >= 2 ? rest : nil
        }()

        let allTokens = foldedTokens(trimmed)
        let significant = allTokens.filter { !genericAnchorPrefixes.contains($0) }
        let requiredTokens = significant.count >= 2 ? significant : allTokens

        let matched = places.filter { place in
            if matchesRoad(trimmed, in: place) { return true }
            if let strippedStreetPrefix, matchesRoad(strippedStreetPrefix, in: place) { return true }
            guard !requiredTokens.isEmpty else { return false }
            let hitTokens = Set(foldedTokens(place.name + " " + place.detail))
            return requiredTokens.allSatisfy { hitTokens.contains($0) }
        }
        guard !matched.isEmpty else { return nil }

        if let target {
            return pick(from: matched, near: target, tolerance: tolerance)
        }
        if let ward, let wardHit = matched.first(where: { matchesRoad(ward, in: $0) }) {
            return wardHit
        }
        return matched.first
    }

    /// Whether the hit's name or address contains `number` as a whole, not inside a longer number.
    /// Slash numbers ("27/289") also match alley phrasing ("27 Ngõ 289", "27 Ng. 289", "27 Hẻm 289")
    /// and space-separated Apple Maps phrasing ("47 84 Ngoc Khanh Lane", "5/33 84 Ngoc Khanh Lane"),
    /// and hyphenated block numbers ("120-A6") match both "120-A6" and "120 A6".
    static func carries(_ number: String, in place: OpenMapServices.Place) -> Bool {
        let text = place.name + " " + place.detail
        let parts = number.split(separator: "/").map { segment in
            segment.split(separator: "-")
                .map { NSRegularExpression.escapedPattern(for: String($0)) }
                .joined(separator: #"(?:-|\s+)"#)
        }
        let sep = #"(?:/|\s*,?\s*(?:ngách|ngach|ngh\.?|ngõ|ngo|ng\.?|hẻm|hem)\s+|\s+)"#
        let core = parts.joined(separator: sep)
        let pattern = #"(?<![\d/])"# + core + #"(?![\d/])"#
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

/// Actions dispatched from the `pebbleopennav://` custom URL scheme.
public enum IncomingAppAction: Equatable, Sendable {
    case openLink(String, startImmediately: Bool)
    case routeCoordinate(Coordinate, name: String?, startImmediately: Bool)
    case routeQuery(String, startImmediately: Bool)
    case stopNavigation
}

/// Parses and resolves map links, `geo:` URIs, raw decimal coordinates, and
/// `pebbleopennav://` URLs without requiring any extra iOS App ID or Share Extension.
public enum MapLinkParser {
    // Compiled once using NSRegularExpression so this compiles cleanly on Swift 5 / Catalyst / Linux-safe syntax.
    private static let rawCoordsRegex = try! NSRegularExpression(
        pattern: #"^\s*(-?\d+(?:\.\d+)?)\s*(?:,\s*|\s+)(-?\d+(?:\.\d+)?)\s*$"#
    )
    private static let embeddedCoordsRegex = try! NSRegularExpression(
        pattern: #"^\s*(?:loc:)?\s*(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)(?:\s*\((.+)\))?\s*$"#,
        options: [.caseInsensitive]
    )
    private static let urlInTextRegex = try! NSRegularExpression(
        pattern: #"https?://[^\s<>\"']+"#,
        options: [.caseInsensitive]
    )
    private static let bangPinRegex = try! NSRegularExpression(
        pattern: #"!3d(-?\d+(?:\.\d+)?)!4d(-?\d+(?:\.\d+)?)"#
    )
    private static let atViewportRegex = try! NSRegularExpression(
        pattern: #"@(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)"#
    )
    /// Dropped-pin links put the coordinates in the path: `/maps/search/21.03,105.81`,
    /// `/maps/place/21.03,+105.81`, `/maps/dir//21.03,105.81`.
    private static let pathCoordsRegex = try! NSRegularExpression(
        pattern: #"/(?:search|place|dir)/(?:[^/]*/)*?(-?\d{1,2}\.\d+),\+?\s*(-?\d{1,3}\.\d+)(?:/|$)"#
    )
    /// Short-link pages embed a static map image: `staticmap?center=21.03%2C105.81`.
    private static let staticMapCenterRegex = try! NSRegularExpression(
        pattern: #"(?:center|markers)=(?:(?:[a-z]+(?:%3A|:)[a-z0-9]+(?:%7C|\|))+)?(-?\d{1,2}\.\d+)(?:%2C|,)(-?\d{1,3}\.\d+)"#,
        options: [.caseInsensitive]
    )
    private static let osmFragmentRegex = try! NSRegularExpression(
        pattern: #"map=\d+(?:\.\d+)?/(-?\d+(?:\.\d+)?)/(-?\d+(?:\.\d+)?)"#
    )
    private static let dmsRegex = try! NSRegularExpression(
        pattern: #"\d+°\d+'"#
    )
    private static let embeddedGoogleMapsURLRegex = try! NSRegularExpression(
        pattern: #"https?://(?:www\.|maps\.)?google\.[a-z.]+/maps[^\s\"'<>\\]+"#,
        options: [.caseInsensitive]
    )

    // MARK: - App URL scheme (`pebbleopennav://`)

    public static func parseAppURL(_ url: URL) -> IncomingAppAction? {
        guard url.scheme?.lowercased() == "pebbleopennav" else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let action = (url.host ?? components?.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? "").lowercased()
        let items = components?.queryItems ?? []

        func value(_ name: String) -> String? {
            guard let raw = items.first(where: { $0.name.lowercased() == name })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return raw
        }

        func boolFlag(_ name: String, default defaultValue: Bool) -> Bool {
            guard let raw = value(name)?.lowercased() else { return defaultValue }
            switch raw {
            case "1", "true", "yes": return true
            case "0", "false", "no": return false
            default: return defaultValue
            }
        }

        switch action {
        case "stop":
            return .stopNavigation
        case "open":
            let go = boolFlag("go", default: false)
            if let target = value("url") ?? value("q") {
                return .openLink(target, startImmediately: go)
            }
            return nil
        case "route":
            let go = boolFlag("go", default: true)
            if let latStr = value("lat"), let lonStr = value("lon"),
               let lat = Double(latStr), let lon = Double(lonStr),
               isValidCoordinate(lat: lat, lon: lon) {
                return .routeCoordinate(Coordinate(lat: lat, lon: lon), name: value("name"), startImmediately: go)
            }
            if let target = value("url") {
                return .openLink(target, startImmediately: go)
            }
            if let query = value("q") {
                if parse(query) != nil {
                    return .openLink(query, startImmediately: go)
                }
                return .routeQuery(query, startImmediately: go)
            }
            return nil
        default:
            return nil
        }
    }

    // MARK: - Map link / coordinate parsing

    public static func parse(_ rawInput: String) -> ParsedMapLink? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Standalone raw coordinates ("21.0285, 105.8542" or "-33.8688 151.2093").
        if let coord = parseRawCoordinates(trimmed) {
            return ParsedMapLink(coordinate: coord, isExactPin: true)
        }

        // 2. `geo:` URI (`geo:lat,lon?q=lat,lon(Label)` or `geo:0,0?q=Place`).
        if trimmed.lowercased().hasPrefix("geo:") {
            return parseGeoURI(trimmed)
        }

        // 3. Extract first http/https URL from share text and keep surrounding text as fallback label.
        guard let extracted = extractFirstURL(from: trimmed) else { return nil }
        return parseURL(extracted.url, fallbackLabel: extracted.fallbackLabel, depth: 0)?
            .withTextLines(extracted.lines)
    }

    /// Parses `rawInput` and, if it is a short map link (`maps.app.goo.gl`, `goo.gl/maps`, etc.),
    /// follows HTTP redirects to extract the final destination coordinates and label.
    public static func resolve(_ rawInput: String) async -> ParsedMapLink? {
        guard let initial = parse(rawInput) else { return nil }
        guard let shortURL = initial.shortURL else { return initial }
        return await followShortLink(initial, shortURL: shortURL).withTextLines(initial.textLines)
    }

    private static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    private static func attemptShortLink(_ initial: ParsedMapLink, shortURL: URL,
                                         timeout: TimeInterval) async -> ParsedMapLink? {
        let tracker = RedirectTracker()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 2
        let session = URLSession(configuration: config, delegate: tracker, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: shortURL)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue(mobileUserAgent, forHTTPHeaderField: "User-Agent")

        var responseData: Data?
        var finalURL: URL?
        do {
            let (data, response) = try await session.data(for: request)
            responseData = data
            finalURL = tracker.bestURL ?? response.url
        } catch {
            finalURL = tracker.bestURL
        }

        if let finalURL,
           let resolved = parseURL(finalURL, fallbackLabel: initial.label, depth: 0),
           resolved.shortURL == nil {
            if resolved.coordinate != nil {
                return resolved
            }
            // Keep label if we find coordinates in the HTML body below.
            if let bodyCoord = responseData.flatMap({ extractFromHTML($0, fallbackLabel: resolved.label ?? initial.label) }) {
                return bodyCoord
            }
            return resolved
        }

        if let bodyParsed = responseData.flatMap({ extractFromHTML($0, fallbackLabel: initial.label) }) {
            return bodyParsed
        }

        return nil
    }

    private static func followShortLink(_ initial: ParsedMapLink, shortURL: URL) async -> ParsedMapLink {
        var best: ParsedMapLink?
        if let first = await attemptShortLink(initial, shortURL: shortURL, timeout: 4.5) {
            if first.coordinate != nil || first.label != nil {
                return first
            }
            best = first
        }

        try? await Task.sleep(nanoseconds: 300_000_000)
        if let second = await attemptShortLink(initial, shortURL: shortURL, timeout: 5.0) {
            if second.coordinate != nil || second.label != nil {
                return second
            }
            best = second
        }

        if best == nil {
            try? await Task.sleep(nanoseconds: 600_000_000)
            if let third = await attemptShortLink(initial, shortURL: shortURL, timeout: 6.0) {
                return third
            }
        }

        return best ?? initial
    }

    // MARK: - Lightweight Google Maps /maps/embed resolver (no JS / WKWebView)

    public struct EmbedPlace: Equatable, Sendable {
        public let coordinate: Coordinate
        public let name: String?
        public let address: String?
        public let ftid: String?

        public init(coordinate: Coordinate, name: String? = nil, address: String? = nil, ftid: String? = nil) {
            self.coordinate = coordinate
            self.name = name
            self.address = address
            self.ftid = ftid
        }
    }

    private static let ftidValueRegex = try! NSRegularExpression(
        pattern: #"^0x[0-9a-f]+:0x[0-9a-f]+$"#,
        options: [.caseInsensitive]
    )
    private static let dataFtidRegex = try! NSRegularExpression(
        pattern: #"!1s(0x[0-9a-f]+:0x[0-9a-f]+)"#,
        options: [.caseInsensitive]
    )

    /// Builds a ~2–4 KB Google Maps `/maps/embed` URL for a resolved Google Maps link.
    /// Returns `hasPlaceID == true` when uniquely keyed by `ftid` or `cid`, or `false` for text queries.
    public static func embedRequest(for url: URL) -> (url: URL, hasPlaceID: Bool)? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else {
            return nil
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let lowerPath = url.path.lowercased()
        let items = components?.queryItems ?? []
        guard isGoogleMapsHost(host: host, lowerPath: lowerPath),
              !isShortener(host: host, lowerPath: lowerPath, items: items) else {
            return nil
        }

        // Priority 1: ftid query param or `!1s0x...:0x...` in /data=.
        if let rawFtid = queryValue("ftid", in: items),
           ftidValueRegex.firstMatch(in: rawFtid, range: NSRange(rawFtid.startIndex..., in: rawFtid)) != nil,
           let embedURL = URL(string: "https://www.google.com/maps/embed?pb=!1m18!1m12!1m3!1d1000!2d0!3d0!2m3!1f0!2f0!3f0!3m2!1i1024!2i768!4f13.1!3m3!1m2!1s\(rawFtid)!2s!5e0!3m2!1sen!2s!4v1") {
            return (embedURL, true)
        }
        let fullStr = url.absoluteString
        for candidate in [fullStr, fullStr.removingPercentEncoding ?? fullStr] {
            let ns = candidate as NSString
            if let match = dataFtidRegex.firstMatch(in: candidate, range: NSRange(location: 0, length: ns.length)),
               match.numberOfRanges >= 2 {
                let ftid = ns.substring(with: match.range(at: 1))
                if let embedURL = URL(string: "https://www.google.com/maps/embed?pb=!1m18!1m12!1m3!1d1000!2d0!3d0!2m3!1f0!2f0!3f0!3m2!1i1024!2i768!4f13.1!3m3!1m2!1s\(ftid)!2s!5e0!3m2!1sen!2s!4v1") {
                    return (embedURL, true)
                }
            }
        }

        // Priority 2: numeric cid.
        if let cid = queryValue("cid", in: items),
           cid.count >= 5, cid.allSatisfy(\.isASCII), cid.allSatisfy(\.isNumber),
           let embedURL = URL(string: "https://www.google.com/maps/embed?origin=mfe&pb=!1m3!3m2!1m1!4s\(cid)") {
            return (embedURL, true)
        }

        // Priority 3: place/query label encoded as unpadded base64url.
        if let text = extractPlaceLabel(url: url, items: items, isGoogleMaps: true, paramLabel: nil, fallbackLabel: nil) {
            let b64u = Data(text.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            if !b64u.isEmpty,
               let embedURL = URL(string: "https://www.google.com/maps/embed?origin=mfe&pb=!1m2!2m1!1z\(b64u)") {
                return (embedURL, false)
            }
        }
        return nil
    }

    /// Parses an exact place record from Google Maps `/maps/embed` HTML (`initEmbed([...])`).
    /// Returns `nil` for categorical multi-result responses, missing records, or placeholder pins.
    public static func parseEmbedHTML(_ data: Data) -> EmbedPlace? {
        let slice = data.prefix(262_144)
        guard let html = String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .isoLatin1),
              let marker = html.range(of: "initEmbed([") else {
            return nil
        }
        let arrayStart = html.index(marker.upperBound, offsetBy: -1)
        var depth = 0
        var inString = false
        var escaped = false
        var arrayEnd: String.Index?
        var idx = arrayStart
        while idx < html.endIndex {
            let ch = html[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "[" {
                    depth += 1
                } else if ch == "]" {
                    depth -= 1
                    if depth == 0 {
                        arrayEnd = html.index(after: idx)
                        break
                    }
                }
            }
            idx = html.index(after: idx)
        }
        guard let end = arrayEnd,
              let jsonData = String(html[arrayStart..<end]).data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: jsonData) else {
            return nil
        }

        func extractPlaceTuple(_ item: Any) -> (ftid: String, fullText: String, coord: Coordinate)? {
            guard let arr = item as? [Any], arr.count >= 3,
                  let ftid = arr[0] as? String,
                  ftidValueRegex.firstMatch(in: ftid, range: NSRange(ftid.startIndex..., in: ftid)) != nil,
                  let fullText = arr[1] as? String,
                  let pair = arr[2] as? [Any], pair.count == 2,
                  !(pair[0] is Bool), !(pair[1] is Bool),
                  let lat = (pair[0] as? NSNumber)?.doubleValue,
                  let lon = (pair[1] as? NSNumber)?.doubleValue,
                  isValidCoordinate(lat: lat, lon: lon),
                  !isPlaceholderCoordinate(lat: lat, lon: lon) else {
                return nil
            }
            return (ftid, fullText, Coordinate(lat: lat, lon: lon))
        }

        func findRecord(_ node: Any) -> (ftid: String, fullText: String, coord: Coordinate, shortName: String?, addressLines: [String])? {
            guard let arr = node as? [Any] else { return nil }
            if arr.count >= 2, let tuple = extractPlaceTuple(arr[0]) {
                var addressLines: [String] = []
                if arr.count >= 3, let rawLines = arr[2] as? [Any], !rawLines.isEmpty {
                    let strings = rawLines.compactMap {
                        ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                    }
                    if strings.count == rawLines.count {
                        addressLines = strings
                    }
                }
                return (tuple.ftid, tuple.fullText, tuple.coord, cleanLabel(arr[1] as? String), addressLines)
            }
            if let tuple = extractPlaceTuple(arr) {
                return (tuple.ftid, tuple.fullText, tuple.coord, nil, [])
            }
            for child in arr {
                if let hit = findRecord(child) {
                    return hit
                }
            }
            return nil
        }

        guard let found = findRecord(root) else { return nil }
        let address: String
        if !found.addressLines.isEmpty {
            address = found.addressLines.joined(separator: ", ")
        } else {
            var fallback = found.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let name = found.shortName {
                let prefix = "\(name), "
                if fallback.count > prefix.count,
                   fallback.lowercased().hasPrefix(prefix.lowercased()) {
                    let rest = String(fallback.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !rest.isEmpty { fallback = rest }
                }
            }
            address = fallback
        }
        return EmbedPlace(coordinate: found.coord, name: found.shortName, address: address.nonEmpty, ftid: found.ftid)
    }

    /// Fetches `/maps/embed` directly over `URLSession` (~2–4 KB HTML, zero JavaScript).
    public static func resolveEmbed(for url: URL, timeout: TimeInterval = 3.5) async -> EmbedPlace? {
        guard let req = embedRequest(for: url) else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 1
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: req.url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue(mobileUserAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return parseEmbedHTML(data)
        } catch {
            return nil
        }
    }

    // MARK: - Internal URL parsing

    private static func parseURL(_ url: URL, fallbackLabel: String?, depth: Int) -> ParsedMapLink? {
        guard depth <= 4,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else {
            return nil
        }

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let path = url.path
        let lowerPath = path.lowercased()
        let items = components?.queryItems ?? []

        // 4. Unwrap Google consent / rate-limit / redirect wrappers.
        if host == "consent.google.com" || host.hasPrefix("consent.google.") {
            if let target = queryValue("continue", in: items),
               let unwrapped = URL(string: target) {
                return parseURL(unwrapped, fallbackLabel: fallbackLabel, depth: depth + 1)
            }
        }
        if isGoogleDomain(host) && (lowerPath == "/sorry/index" || lowerPath.hasPrefix("/sorry/")) {
            if let target = queryValue("continue", in: items),
               let unwrapped = URL(string: target) {
                return parseURL(unwrapped, fallbackLabel: fallbackLabel, depth: depth + 1)
            }
        }
        if isGoogleDomain(host) && lowerPath == "/url" {
            if let target = queryValue("q", in: items) ?? queryValue("url", in: items),
               let unwrapped = URL(string: target) {
                return parseURL(unwrapped, fallbackLabel: fallbackLabel, depth: depth + 1)
            }
        }

        // 5. Known map shorteners requiring redirect resolution.
        if isShortener(host: host, lowerPath: lowerPath, items: items) {
            return ParsedMapLink(coordinate: nil, isExactPin: false, label: fallbackLabel, shortURL: url)
        }

        // 6. Recognize supported map hosts only (ignore unrelated web URLs).
        let isGoogleMaps = isGoogleMapsHost(host: host, lowerPath: lowerPath)
        let isAppleMaps = host == "maps.apple.com" || host == "maps.apple"
        let isOSM = host == "openstreetmap.org" || host == "www.openstreetmap.org"
        guard isGoogleMaps || isAppleMaps || isOSM else { return nil }

        // 7. Extract coordinates in strict priority order.
        var coordinate: Coordinate?
        var isExactPin = false
        var paramLabel: String?

        // Priority 1: Google exact place pin `!3d<lat>!4d<lon>` (take the last match for /dir/ destinations).
        if isGoogleMaps {
            let fullString = url.absoluteString
            let decoded = fullString.removingPercentEncoding ?? fullString
            if let pin = lastMatchCoordinate(in: fullString, regex: bangPinRegex)
                ?? lastMatchCoordinate(in: decoded, regex: bangPinRegex) {
                coordinate = pin
                isExactPin = true
            }
        }

        // Priority 1b: coordinates in the path of a dropped-pin link.
        if coordinate == nil, isGoogleMaps {
            let decodedPath = path.removingPercentEncoding ?? path
            if let pin = firstMatchCoordinate(in: decodedPath, regex: pathCoordsRegex) {
                coordinate = pin
                isExactPin = true
            }
        }

        // Priority 2: Explicit query parameters.
        let coordKeys = ["destination", "daddr", "q", "query", "ll", "coordinate", "sll", "center"]
        for key in coordKeys {
            guard let rawVal = queryValue(key, in: items) else { continue }
            if let parsed = parseEmbeddedCoordinate(rawVal) {
                if coordinate == nil,
                   !isPlaceholderCoordinate(lat: parsed.coordinate.lat, lon: parsed.coordinate.lon) {
                    coordinate = parsed.coordinate
                    isExactPin = true
                }
                if paramLabel == nil, let lbl = cleanLabel(parsed.label) {
                    paramLabel = lbl
                }
                if coordinate != nil && paramLabel != nil { break }
            }
        }

        // Priority 3: OSM marker pin (`mlat` & `mlon`).
        if coordinate == nil, isOSM,
           let latStr = queryValue("mlat", in: items), let lonStr = queryValue("mlon", in: items),
           let lat = Double(latStr), let lon = Double(lonStr),
           isValidCoordinate(lat: lat, lon: lon),
           !isPlaceholderCoordinate(lat: lat, lon: lon) {
            coordinate = Coordinate(lat: lat, lon: lon)
            isExactPin = true
        }

        // Priority 4: Google viewport fallback (`@<lat>,<lon>`).
        if coordinate == nil, isGoogleMaps {
            let target = url.absoluteString.removingPercentEncoding ?? url.absoluteString
            if let vp = firstMatchCoordinate(in: target, regex: atViewportRegex) {
                coordinate = vp
                isExactPin = false
            }
        }

        // Priority 5: OSM fragment viewport fallback (`#map=<zoom>/<lat>/<lon>`).
        if coordinate == nil, isOSM, let fragment = components?.fragment {
            if let vp = firstMatchCoordinate(in: fragment, regex: osmFragmentRegex) {
                coordinate = vp
                isExactPin = false
            }
        }

        // 8. Extract clean place label.
        let label = extractPlaceLabel(
            url: url,
            items: items,
            isGoogleMaps: isGoogleMaps,
            paramLabel: paramLabel,
            fallbackLabel: fallbackLabel
        )

        let hasGooglePlaceID = isGoogleMaps
            && (queryValue("ftid", in: items) != nil || queryValue("cid", in: items) != nil)
        guard coordinate != nil || label != nil || hasGooglePlaceID else { return nil }
        return ParsedMapLink(coordinate: coordinate, isExactPin: isExactPin, label: label,
                             shortURL: nil, resolvedURL: url)
    }

    private static func parseGeoURI(_ raw: String) -> ParsedMapLink? {
        let afterScheme = String(raw.dropFirst(4))
        let parts = afterScheme.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let coordPart = String(parts[0]).split(separator: ";", maxSplits: 1)[0]
        var coordinate = parseCoordinatePair(String(coordPart))
        var label: String?

        if parts.count == 2 {
            let queryString = String(parts[1])
            var comps = URLComponents()
            comps.query = queryString
            if let q = queryValue("q", in: comps.queryItems ?? []) {
                if let embedded = parseEmbeddedCoordinate(q) {
                    coordinate = embedded.coordinate
                    label = cleanLabel(embedded.label)
                } else {
                    label = cleanLabel(q)
                }
            }
        }

        // Never return Null Island / placeholder coordinates (e.g. `geo:0,0?q=Place` means "search q").
        if let c = coordinate, isPlaceholderCoordinate(lat: c.lat, lon: c.lon) {
            coordinate = nil
        }

        guard coordinate != nil || label != nil else { return nil }
        return ParsedMapLink(coordinate: coordinate, isExactPin: coordinate != nil, label: label, shortURL: nil)
    }

    private static func extractFromHTML(_ data: Data, fallbackLabel: String?) -> ParsedMapLink? {
        let slice = data.prefix(524_288)
        guard let html = String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .isoLatin1) else {
            return nil
        }
        // Unescape common JSON/HTML escapes found inside Google Maps short-link pages.
        let normalized = html
            .replacingOccurrences(of: #"\/"#, with: "/")
            .replacingOccurrences(of: #"\u0026"#, with: "&")
            .replacingOccurrences(of: #"\u003d"#, with: "=")
            .replacingOccurrences(of: "&amp;", with: "&")

        let ns = normalized as NSString
        let urlMatches = embeddedGoogleMapsURLRegex.matches(in: normalized, range: NSRange(location: 0, length: ns.length))
        for match in urlMatches {
            let candidate = ns.substring(with: match.range)
            if let url = URL(string: candidate),
               let parsed = parseURL(url, fallbackLabel: fallbackLabel, depth: 0),
               let coord = parsed.coordinate,
               !isPlaceholderCoordinate(lat: coord.lat, lon: coord.lon) {
                return parsed
            }
        }

        if let pin = lastMatchCoordinate(in: normalized, regex: bangPinRegex) {
            return ParsedMapLink(coordinate: pin, isExactPin: true, label: fallbackLabel, shortURL: nil)
        }
        // og:image / static map of the place: centred on it, ignoring Google's dummy US-center / low-zoom fallback.
        if let centre = staticMapCoordinate(in: normalized) {
            return ParsedMapLink(coordinate: centre, isExactPin: false, label: fallbackLabel, shortURL: nil)
        }
        return nil
    }

    private static let staticMapZoomRegex = try! NSRegularExpression(
        pattern: #"zoom=([0-9]+)"#,
        options: [.caseInsensitive]
    )

    private static func staticMapCoordinate(in text: String) -> Coordinate? {
        let ns = text as NSString
        for match in staticMapCenterRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges >= 3 else { continue }
            let latStr = ns.substring(with: match.range(at: 1))
            let lonStr = ns.substring(with: match.range(at: 2))
            guard let lat = Double(latStr), let lon = Double(lonStr),
                  isValidCoordinate(lat: lat, lon: lon) else { continue }
            if isPlaceholderCoordinate(lat: lat, lon: lon) { continue }
            let tailStart = match.range.location + match.range.length
            let tailLen = min(120, ns.length - tailStart)
            if tailLen > 0,
               let zm = staticMapZoomRegex.firstMatch(in: text, range: NSRange(location: tailStart, length: tailLen)),
               let zoom = Int(ns.substring(with: zm.range(at: 1))),
               zoom <= 6 {
                continue
            }
            return Coordinate(lat: lat, lon: lon)
        }
        return nil
    }

    private static let zoomedAtViewportRegex = try! NSRegularExpression(
        pattern: #"@(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?),(\d+(?:\.\d+)?)z"#,
        options: [.caseInsensitive]
    )

    /// Extracts a place-level coordinate from a live Google Maps web URL or DOM snippet
    /// (used by the hidden `WKWebView` fallback). Prefers exact `!3d!4d` pins, then zoomed-in
    /// `@lat,lon,<zoom>z` (`zoom >= 13`) or zoomed-in `staticmap` centers, ignoring default
    /// world/country viewports and placeholder coordinates (`(0, 0)`, dummy US center).
    public static func extractZoomedCoordinate(fromWebText text: String) -> Coordinate? {
        let normalized = text
            .replacingOccurrences(of: #"\/"#, with: "/")
            .replacingOccurrences(of: #"\u0026"#, with: "&")
            .replacingOccurrences(of: #"\u003d"#, with: "=")
            .replacingOccurrences(of: "&amp;", with: "&")
        let decoded = normalized.removingPercentEncoding ?? normalized
        if let pin = lastMatchCoordinate(in: normalized, regex: bangPinRegex)
            ?? lastMatchCoordinate(in: decoded, regex: bangPinRegex) {
            return pin
        }
        let ns = decoded as NSString
        for match in zoomedAtViewportRegex.matches(in: decoded, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges >= 4,
                  let lat = Double(ns.substring(with: match.range(at: 1))),
                  let lon = Double(ns.substring(with: match.range(at: 2))),
                  let zoom = Double(ns.substring(with: match.range(at: 3))),
                  zoom >= 13,
                  isValidCoordinate(lat: lat, lon: lon) else { continue }
            if isPlaceholderCoordinate(lat: lat, lon: lon) { continue }
            return Coordinate(lat: lat, lon: lon)
        }
        return staticMapCoordinate(in: normalized)
    }

    // MARK: - Helpers

    private static func isGoogleDomain(_ host: String) -> Bool {
        host == "google.com"
            || host == "www.google.com"
            || host == "m.google.com"
            || host.range(of: #"^(?:www\.|m\.)?google\.[a-z]{2,3}(?:\.[a-z]{2})?$"#, options: .regularExpression) != nil
    }

    private static func isGoogleMapsHost(host: String, lowerPath: String) -> Bool {
        if host.hasPrefix("maps.google.") || host.contains(".maps.google.") {
            return true
        }
        return isGoogleDomain(host) && (lowerPath == "/maps" || lowerPath.hasPrefix("/maps/"))
    }

    private static func isShortener(host: String, lowerPath: String, items: [URLQueryItem]) -> Bool {
        if host == "maps.app.goo.gl" { return true }
        if host == "goo.gl" {
            return lowerPath.hasPrefix("/maps") || lowerPath.split(separator: "/").count == 1
        }
        if host == "g.co" { return lowerPath.hasPrefix("/maps") }
        if host == "maps.apple" {
            let directKeys: Set<String> = ["ll", "coordinate", "q", "query", "daddr", "destination", "sll", "center"]
            return !items.contains { directKeys.contains($0.name.lowercased()) }
        }
        if host == "osm.org" || host == "www.osm.org" { return lowerPath.hasPrefix("/go/") }
        return false
    }

    private static func extractFirstURL(from text: String) -> (url: URL, fallbackLabel: String?, lines: [String])? {
        let ns = text as NSString
        guard let match = urlInTextRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        var urlText = ns.substring(with: match.range)
        let trailingPunct = CharacterSet(charactersIn: ".,;>]")
        while let last = urlText.unicodeScalars.last {
            if trailingPunct.contains(last) {
                urlText.removeLast()
            } else if last == ")" {
                let opens = urlText.filter { $0 == "(" }.count
                let closes = urlText.filter { $0 == ")" }.count
                if closes > opens { urlText.removeLast() } else { break }
            } else {
                break
            }
        }
        guard let url = URL(string: urlText) else { return nil }

        let before = ns.substring(to: match.range.location)
        let after = ns.substring(from: match.range.location + match.range.length)
        let remainder = (before + " " + after)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-–—:,|"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback: String? = (!remainder.isEmpty && remainder.count <= 120 && !isPlaceholderLabel(remainder))
            ? remainder
            : nil
        let lines = (before + "\n" + after)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "-–—:|")) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= 200 && !isPlaceholderLabel($0) }
        return (url, fallback, lines)
    }

    private static let placeholderLabels: Set<String> = [
        "google maps", "maps", "apple maps", "openstreetmap",
        "loading", "loading...", "loading…", "đang tải", "đang tải...", "đang tải…",
        "shared location", "vị trí được chia sẻ",
        "dropped pin", "marked location", "ghim đã thả", "vị trí đã đánh dấu",
        "unnamed road", "đường không tên",
    ]

    private static func isPlaceholderLabel(_ text: String) -> Bool {
        let normalized = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return normalized.isEmpty || placeholderLabels.contains(normalized)
    }

    private static func extractPlaceLabel(
        url: URL,
        items: [URLQueryItem],
        isGoogleMaps: Bool,
        paramLabel: String?,
        fallbackLabel: String?
    ) -> String? {
        if isGoogleMaps {
            let rawPath = url.path
            let rawComponents = rawPath.split(separator: "/").map(String.init)
            if let placeIdx = rawComponents.firstIndex(where: { $0.lowercased() == "place" }),
               placeIdx + 1 < rawComponents.count {
                let decoded = decodePlusAndPercent(rawComponents[placeIdx + 1])
                if let clean = cleanLabel(decoded) { return clean }
            }
            if let dirIdx = rawComponents.firstIndex(where: { $0.lowercased() == "dir" }),
               dirIdx + 1 < rawComponents.count {
                let tail = rawComponents[(dirIdx + 1)...].prefix {
                    !$0.hasPrefix("@") && !$0.lowercased().hasPrefix("data=")
                }
                if let last = tail.last {
                    let decoded = decodePlusAndPercent(last)
                    if let clean = cleanLabel(decoded) { return clean }
                }
            }
        }

        if let paramLabel { return paramLabel }

        let labelKeys = ["name", "q", "query", "destination", "daddr", "address"]
        for key in labelKeys {
            guard let raw = queryValue(key, in: items) else { continue }
            if let embedded = parseEmbeddedCoordinate(raw) {
                if let clean = cleanLabel(embedded.label) { return clean }
                continue
            }
            let stripped = raw.lowercased().hasPrefix("loc:") ? String(raw.dropFirst(4)) : raw
            if let clean = cleanLabel(decodePlusAndPercent(stripped)) {
                return clean
            }
        }

        return cleanLabel(fallbackLabel)
    }

    private static func decodePlusAndPercent(_ value: String) -> String {
        let withSpaces = value.replacingOccurrences(of: "+", with: " ")
        return withSpaces.removingPercentEncoding ?? withSpaces
    }

    private static func cleanLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isPlaceholderLabel(trimmed) else { return nil }
        // Ignore raw coordinate strings and DMS labels like 21°01'42.6"N 105°51'15.1"E.
        if parseCoordinatePair(trimmed) != nil { return nil }
        let ns = trimmed as NSString
        if dmsRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) != nil {
            return nil
        }
        return trimmed
    }

    private static func queryValue(_ name: String, in items: [URLQueryItem]) -> String? {
        let lower = name.lowercased()
        guard let val = items.first(where: { $0.name.lowercased() == lower })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !val.isEmpty else { return nil }
        return val
    }

    private static func parseRawCoordinates(_ text: String) -> Coordinate? {
        let ns = text as NSString
        guard let match = rawCoordsRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges == 3 else { return nil }
        let latStr = ns.substring(with: match.range(at: 1))
        let lonStr = ns.substring(with: match.range(at: 2))
        // Require at least one decimal point so house numbers ("54 123") aren't treated as coordinates.
        guard latStr.contains(".") || lonStr.contains(".") else { return nil }
        guard let lat = Double(latStr), let lon = Double(lonStr),
              isValidCoordinate(lat: lat, lon: lon),
              !isPlaceholderCoordinate(lat: lat, lon: lon) else { return nil }
        return Coordinate(lat: lat, lon: lon)
    }

    private static func parseCoordinatePair(_ text: String) -> Coordinate? {
        let stripped = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = stripped.split(separator: ",", maxSplits: 2)
        guard parts.count == 2,
              let lat = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let lon = Double(parts[1].trimmingCharacters(in: .whitespaces)),
              isValidCoordinate(lat: lat, lon: lon) else { return nil }
        return Coordinate(lat: lat, lon: lon)
    }

    private static func parseEmbeddedCoordinate(_ text: String) -> (coordinate: Coordinate, label: String?)? {
        let decoded = decodePlusAndPercent(text)
        let ns = decoded as NSString
        guard let match = embeddedCoordsRegex.firstMatch(in: decoded, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 3 else { return nil }
        let latStr = ns.substring(with: match.range(at: 1))
        let lonStr = ns.substring(with: match.range(at: 2))
        guard let lat = Double(latStr), let lon = Double(lonStr),
              isValidCoordinate(lat: lat, lon: lon) else { return nil }
        var label: String?
        if match.numberOfRanges >= 4, match.range(at: 3).location != NSNotFound {
            label = ns.substring(with: match.range(at: 3))
        }
        return (Coordinate(lat: lat, lon: lon), label)
    }

    private static func firstMatchCoordinate(in text: String, regex: NSRegularExpression) -> Coordinate? {
        let ns = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges >= 3 else { continue }
            let latStr = ns.substring(with: match.range(at: 1))
            let lonStr = ns.substring(with: match.range(at: 2))
            if let lat = Double(latStr), let lon = Double(lonStr),
               isValidCoordinate(lat: lat, lon: lon),
               !isPlaceholderCoordinate(lat: lat, lon: lon) {
                return Coordinate(lat: lat, lon: lon)
            }
        }
        return nil
    }

    private static func lastMatchCoordinate(in text: String, regex: NSRegularExpression) -> Coordinate? {
        let ns = text as NSString
        var found: Coordinate?
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges >= 3 else { continue }
            let latStr = ns.substring(with: match.range(at: 1))
            let lonStr = ns.substring(with: match.range(at: 2))
            if let lat = Double(latStr), let lon = Double(lonStr),
               isValidCoordinate(lat: lat, lon: lon),
               !isPlaceholderCoordinate(lat: lat, lon: lon) {
                found = Coordinate(lat: lat, lon: lon)
            }
        }
        return found
    }

    /// True for placeholder coordinates that never represent a real shared destination:
    /// Null Island `(0, 0)` (emitted by uninitialized JS / protobufs) and Google's dummy US center.
    public static func isPlaceholderCoordinate(lat: Double, lon: Double) -> Bool {
        if abs(lat) < 0.001 && abs(lon) < 0.001 { return true }
        if abs(lat - 37.0625) < 0.01 && abs(lon - -95.677068) < 0.01 { return true }
        return false
    }

    private static func isValidCoordinate(lat: Double, lon: Double) -> Bool {
        lat.isFinite && lon.isFinite && (-90...90).contains(lat) && (-180...180).contains(lon)
    }

    // MARK: - Redirect tracking

    private final class RedirectTracker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _hops = 0
        private var _bestURL: URL?
        private var _bestRank = -1
        private static let maxHops = 6

        var bestURL: URL? {
            lock.lock()
            defer { lock.unlock() }
            return _bestURL
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let targetURL = request.url else {
                completionHandler(nil)
                return
            }

            let allowFollow: Bool = {
                lock.lock()
                defer { lock.unlock() }
                _hops += 1
                let parsed = MapLinkParser.parseURL(targetURL, fallbackLabel: nil, depth: 0)
                let rank: Int
                if let parsed, parsed.shortURL == nil {
                    if parsed.coordinate != nil {
                        rank = 3
                    } else if parsed.label != nil {
                        rank = 2
                    } else if parsed.resolvedURL != nil {
                        rank = 1
                    } else {
                        rank = 0
                    }
                } else {
                    rank = 0
                }
                if rank >= _bestRank {
                    _bestURL = targetURL
                    _bestRank = rank
                }
                if rank >= 1 {
                    // Stop as soon as we have a resolved map URL (coordinates, label, or ftid/cid)
                    // instead of following further redirects and downloading an 800 KB JS page.
                    return false
                }
                return _hops < Self.maxHops
            }()

            completionHandler(allowFollow ? request : nil)
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
