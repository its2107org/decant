import Foundation

/// A wine's identity in a standard shape, as read from a label (or typed in) by Claude.
struct WineDetails: Codable, Equatable {
    var identified: Bool
    var producer: String
    var name: String
    var vintage: Int?
    var style: String
    var grapes: [String]
    var country: String
    var region: String
    var subregion: String
    var appellation: String
    var classification: String
    var abv: Double?
    var bottleSizeML: Int?
    var labelText: String

    /// How the wine is searched for: "Domaine Marquis d'Angerville Volnay Clos des Ducs 1er Cru 2019".
    var searchName: String {
        var parts = [producer]
        if !name.isEmpty, !producer.localizedCaseInsensitiveContains(name) { parts.append(name) }
        if let vintage { parts.append(String(vintage)) }
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    var nameWithoutVintage: String {
        [producer, name].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Everything that pins down which wine this is, for matching against other sites.
    var fullDescription: String {
        var lines = ["Producer: \(producer)"]
        if !name.isEmpty { lines.append("Wine: \(name)") }
        lines.append("Vintage: \(vintage.map(String.init) ?? "non-vintage")")
        let place = [appellation, subregion, region, country].filter { !$0.isEmpty }
        if !place.isEmpty { lines.append("From: \(place.joined(separator: ", "))") }
        if !classification.isEmpty { lines.append("Classification: \(classification)") }
        if !grapes.isEmpty { lines.append("Grapes: \(grapes.joined(separator: ", "))") }
        if !labelText.isEmpty { lines.append("Label reads: \(labelText)") }
        return lines.joined(separator: "\n")
    }
}

/// One shop's price for the wine.
struct StoreOffer: Codable, Equatable, Identifiable, Hashable {
    var store: String
    var price: Double
    var vintage: String
    var bottleSize: String
    var url: String

    var id: String { store + url + String(price) }
}

/// What a New York price check found.
struct PriceReport: Codable, Equatable {
    var offers: [StoreOffer]
    var low: Double?
    var high: Double?
    var typical: Double?
    var note: String

    enum Verdict: String {
        case good, fair, high

        var label: String {
            switch self {
            case .good: "Good price"
            case .fair: "Fair price"
            case .high: "On the high side"
            }
        }
    }

    /// Compares a shelf price with what New York shops charge.
    func verdict(for shelfPrice: Double) -> Verdict? {
        guard let typical, typical > 0 else { return nil }
        let floor = low ?? typical
        if shelfPrice <= max(floor, typical * 0.95) { return .good }
        if shelfPrice <= typical * 1.10 { return .fair }
        return .high
    }
}

/// A Vinous review as shown on Vinous to a signed-in subscriber.
/// One critic's review of one wine and vintage.
struct VinousReviewItem: Codable, Equatable, Hashable {
    var score: String
    var critic: String
    var date: String
    var drinkWindow: String
    var note: String
}

struct VinousReview: Codable, Equatable {
    var found: Bool
    var signedIn: Bool
    var score: String
    var critic: String
    var drinkWindow: String
    var note: String
    var url: String
    /// The vintage the review is for, e.g. "2022". May differ from the bottle's when its own vintage isn't reviewed yet.
    var vintage: String = ""
    /// The wine as Vinous names it, e.g. "2019 Pinot Noir Eola-Amity Hills Cuvée".
    var pageWine: String = ""
    /// Every review of this exact wine and vintage, newest first.
    var reviews: [VinousReviewItem] = []

    /// True for a barrel-sample range such as "92-94".
    static func isBarrelRange(_ score: String) -> Bool {
        score.contains("-") || score.contains("–")
    }

    /// Headline score and critic label from reviews ordered newest first.
    /// Keeps each critic's newest review, and excludes barrel ranges whenever a finished point score exists.
    static func headline(from items: [VinousReviewItem]) -> (score: String, critic: String) {
        let scored = items.filter { Wine.scoreValue($0.score) != nil }
        guard !scored.isEmpty else { return ("", "") }

        // Finished (bottled) scores win over barrel ranges; then each critic's latest one counts.
        let finishedScored = scored.filter { !isBarrelRange($0.score) }
        let pool = finishedScored.isEmpty ? scored : finishedScored
        var seenCritics: Set<String> = []
        var latestPerCritic: [VinousReviewItem] = []
        for (index, item) in pool.enumerated() {
            let trimmed = item.critic.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let key = trimmed.isEmpty ? "#\(index)" : trimmed
            if seenCritics.insert(key).inserted {
                latestPerCritic.append(item)
            }
        }

        let finished = latestPerCritic.filter { !isBarrelRange($0.score) }
        let effective = finished.isEmpty ? latestPerCritic : finished

        if effective.count >= 2 {
            return (average(effective.map(\.score)), "Average of \(effective.count) critics")
        }

        let chosen = effective[0]
        let name = chosen.critic.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            let key = name.lowercased()
            let tastings = scored.filter { $0.critic.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key }.count
            return (chosen.score, tastings > 1 ? "\(name) (\(tastings) tastings)" : name)
        }
        return (chosen.score, "")
    }

    /// The average of several scores, e.g. "93" or "93.5"; "92-94" counts as 93.
    static func average(_ scores: [String]) -> String {
        let values = scores.compactMap { Wine.scoreValue($0) }
        guard !values.isEmpty else { return "" }
        if values.count == 1 { return scores.first { Wine.scoreValue($0) != nil } ?? "" }
        let mean = (values.reduce(0, +) / Double(values.count) * 10).rounded() / 10
        return mean == mean.rounded() ? String(Int(mean)) : String(format: "%.1f", mean)
    }

    func isSameVintage(as wine: WineDetails) -> Bool {
        guard let v = wine.vintage else { return vintage.isEmpty || vintage.uppercased() == "NV" }
        return vintage.isEmpty || vintage == String(v)
    }
}
