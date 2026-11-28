import CoreLocation
import Foundation
import MapKit
import SwiftUI

// Photon (Apache-2.0) uses OpenStreetMap data, which is in WGS-84.
// Public service: https://github.com/komoot/photon — light interactive use only.
// No account, API key, device location or background polling is needed.
actor CommunityPOISearch {
    static let shared = CommunityPOISearch()

    struct Place: Sendable {
        let name: String
        let address: String
        let latitude: Double
        let longitude: Double
    }

    private struct Response: Decodable {
        struct Feature: Decodable {
            struct Geometry: Decodable {
                let type: String
                let coordinates: [Double]
            }
            struct Properties: Decodable {
                let name: String?
                let street: String?
                let housenumber: String?
                let district: String?
                let city: String?
                let county: String?
                let state: String?
                let country: String?
                let countrycode: String?
            }
            let geometry: Geometry
            let properties: Properties
        }
        let features: [Feature]
    }

    private struct Cached {
        let date: Date
        let places: [Place]
    }
    private var cache: [String: Cached] = [:]
    private var lastRequest = Date.distantPast
    private var cooldownUntil = Date.distantPast
    private var busy = false

    func search(_ query: String, chinaFirst: Bool) async throws -> [Place] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 160 else { return [] }
        let key = (chinaFirst ? "CN:" : "WORLD:") + text.lowercased()
        let now = Date()
        if let cached = cache[key], now.timeIntervalSince(cached.date) < 3600 {
            return cached.places
        }
        guard !busy, now >= cooldownUntil else { return [] }
        busy = true
        defer { busy = false }
        // A single explicit search, at most one request per second, with
        // a bounded cache. Do not send keystrokes or the current GPS position.
        let delay = 1.0 - now.timeIntervalSince(lastRequest)
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        try Task.checkCancellation()
        var components = URLComponents()
        components.scheme = "https"
        components.host = "photon.komoot.io"
        components.path = "/api/"
        components.queryItems = [URLQueryItem(name: "q", value: text), URLQueryItem(name: "limit", value: "12")]
        if chinaFirst { components.queryItems?.append(URLQueryItem(name: "countrycode", value: "CN")) }
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("Reloc-Community-POI/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        lastRequest = Date()
        let (data, rawResponse) = try await URLSession.shared.data(for: request)
        guard let response = rawResponse as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if response.statusCode == 429 || response.statusCode == 503 {
            cooldownUntil = Date().addingTimeInterval(300)
        }
        guard response.statusCode == 200, data.count <= 1_000_000 else { throw URLError(.badServerResponse) }
        let result = try JSONDecoder().decode(Response.self, from: data)
        var places: [Place] = []
        for item in result.features.prefix(12) {
            let p = item.properties
            let coords = item.geometry.coordinates
            guard item.geometry.type == "Point", coords.count == 2,
                  coords[0].isFinite, coords[1].isFinite,
                  (-180.0...180.0).contains(coords[0]), (-90.0...90.0).contains(coords[1]),
                  !chinaFirst || p.countrycode?.uppercased() == "CN" else { continue }
            let name = p.name ?? p.street ?? p.city ?? ""
            guard !name.isEmpty else { continue }
            var address: [String] = []
            for part in [p.country, p.state, p.county, p.city, p.district, p.street, p.housenumber].compactMap({ $0 }) {
                if !part.isEmpty, !address.contains(part) { address.append(part) }
            }
            guard !places.contains(where: { $0.name == name && abs($0.latitude - coords[1]) < 0.00001 && abs($0.longitude - coords[0]) < 0.00001 }) else { continue }
            places.append(Place(name: name, address: address.joined(separator: " · "), latitude: coords[1], longitude: coords[0]))
        }
        // Prefer exact matches, then names containing all the query characters
        // in order (e.g. 状元桥小学 → 状元桥路小学). Keep the server's
        // relevance order within each group. Never auto-select a fuzzy result.
        func rank(_ name: String) -> Int {
            let needle = Array(text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN")))
            let haystack = Array(name.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN")))
            if needle == haystack { return 0 }
            if String(haystack).contains(String(needle)) { return 1 }
            var index = 0
            for character in haystack where index < needle.count {
                if character == needle[index] { index += 1 }
            }
            return index == needle.count ? 2 : 3
        }
        places = places.enumerated().sorted { lhs, rhs in
            let a = rank(lhs.element.name), b = rank(rhs.element.name)
            return a == b ? lhs.offset < rhs.offset : a < b
        }.map(\.element)
        if cache.count >= 64, let oldest = cache.min(by: { $0.value.date < $1.value.date })?.key { cache.removeValue(forKey: oldest) }
        cache[key] = Cached(date: Date(), places: places)
        return places
    }
}
