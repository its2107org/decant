import Foundation

/// Finds what the owner's chosen New York wine shops charge for a wine.
///
/// Shops whose websites answer searches directly are asked directly, and Claude picks out the listings
/// that are this exact wine. The other shops on his list are checked with a web search limited to their sites.
enum PriceChecker {
    /// Shops whose own search gives exact, current prices.
    static let directShops: [(name: String, domain: String)] = [
        ("Chambers Street Wines", "chambersstwines.com"),
        ("Crush Wine & Spirits", "crushwineco.com"),
        ("67 Wine", "67wine.com"),
        ("PJ Wine", "pjwine.com"),
        ("Zachys", "zachys.com")
    ]

    /// The rest of the owner's list (agreed 25 Oct 2026). Their sites don't answer apps directly.
    static let searchedShops: [(name: String, domain: String)] = [
        ("Mister Wright Fine Wines", "misterwrightfinewines.com"),
        ("Astor Wines & Spirits", "astorwines.com"),
        ("Flatiron Wines", "flatiron-wines.com"),
        ("K&L Wine Merchants", "klwines.com"),
        ("Park Avenue Liquor Shop (K&L)", "parkaveliquor.com"),
        ("Sherry-Lehmann", "sherry-lehmann.com"),
        ("Morrell & Company", "morrellwine.com"),
        ("Union Square Wines", "unionsquarewines.com"),
        ("Garnet Wines", "garnetwine.com"),
        ("Acker", "ackerwines.com"),
        ("Gotham Wines", "gothamwines.com"),
        ("Italian Wine Merchants", "italianwinemerchants.com"),
        ("Bowery & Vine", "boweryandvine.com"),
        ("Discovery Wines", "discoverywines.com")
    ]

    /// A product a shop's own search returned.
    struct Listing: Equatable, Sendable {
        var store: String
        var title: String
        var price: Double
        var url: String
        var vendor: String = ""
        var productType: String = ""
        var slug: String = ""
    }

    /// Remembers shops that just turned Decant away twice running (429/5xx), skipping them for two
    /// minutes. A slow answer on poor signal never counts.
    actor ShopCircuitBreaker {
        private let cooldown: TimeInterval
        private var openUntil: [String: Date] = [:]
        private var failures: [String: Int] = [:]

        init(cooldown: TimeInterval = 120) {
            self.cooldown = cooldown
        }

        func isOpen(_ domain: String, now: Date = Date()) -> Bool {
            guard let until = openUntil[domain] else { return false }
            if now < until { return true }
            openUntil.removeValue(forKey: domain)
            return false
        }

        func recordFailure(_ domain: String, now: Date = Date()) {
            failures[domain, default: 0] += 1
            if failures[domain, default: 0] >= 2 {
                openUntil[domain] = now.addingTimeInterval(cooldown)
                failures[domain] = 0
            }
        }

        func recordSuccess(_ domain: String) {
            failures[domain] = 0
        }
    }

    private static let circuitBreaker = ShopCircuitBreaker()
    private static let safariUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    static func check(_ wine: WineDetails) async throws -> PriceReport {
        async let listings = directListings(for: wine)
        async let searched = searchOtherShops(wine)
        let picked = (try? await pick(from: await listings, wine: wine)) ?? []
        var report: PriceReport
        do {
            report = try await searched
        } catch {
            // Without the searched shops, the direct ones are still worth showing.
            if picked.isEmpty { throw error }
            report = PriceReport(offers: [], low: nil, high: nil, typical: nil, note: "")
        }
        report.offers = merge(picked, report.offers)
        report.low = nil
        report.high = nil
        report.typical = nil
        return tidy(report, vintage: wine.vintage, bottleML: wine.bottleSizeML ?? 750)
    }

    /// Puts both halves together, dropping a shop's second listing of the same bottle at the same price.
    static func merge(_ first: [StoreOffer], _ second: [StoreOffer]) -> [StoreOffer] {
        var out: [StoreOffer] = []
        for offer in first + second where !out.contains(where: {
            $0.store == offer.store && $0.price == offer.price && $0.vintage == offer.vintage && $0.bottleSize == offer.bottleSize
        }) {
            out.append(offer)
        }
        return out
    }

    // MARK: - Shops searched directly

    private static let queryClassificationWords: Set<String> = [
        "1er", "premier", "grand", "cru", "docg", "doc", "aoc", "aop", "igt", "ava",
        "reserva", "riserva", "gran", "classico", "superiore", "vina", "brut"
    ]
    private static let queryTitlePrefixes: Set<String> = [
        "marquis", "comte", "comtesse", "baron", "baronne", "prince", "princesse",
        "dr", "mr", "mme", "monsieur", "madame"
    ]
    private static let leadingArticles: Set<String> = [
        "le", "la", "les", "l", "il", "lo", "el", "los", "las", "the", "de", "du", "des", "di", "da"
    ]
    private static let genericCuveeWords: Set<String> = [
        "pinot", "noir", "chardonnay", "cabernet", "sauvignon", "merlot", "syrah", "shiraz",
        "riesling", "nebbiolo", "grenache", "sangiovese", "tempranillo", "malbec", "zinfandel",
        "red", "white", "rose", "rouge", "blanc", "blancs", "noirs", "bianco", "rosso", "tinto", "blanco", "brut", "sec",
        "cuvee", "reserve"
    ]
    private static let preFilterStopWords: Set<String> = [
        "delle", "degli", "dello", "aux", "sur", "sous", "avec", "pour", "san", "saint", "sainte", "santa",
        "valley", "hills", "mountains", "cotes", "cote", "cuvee", "special", "selection", "old", "vines", "vieilles", "vignes"
    ]

    /// Crisp 2–4 word queries for Shopify's strict all-token search: strips generic producer words,
    /// initials and classification terms so European wines still match.
    static func queries(for wine: WineDetails) -> [String] {
        func rawTokens(_ s: String) -> [String] {
            s.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en"))
                .replacingOccurrences(of: #"\b(18|19|20)\d\d\b"#, with: "", options: .regularExpression)
                .split(whereSeparator: \.isWhitespace).map(String.init)
        }
        func trimPunctuation(_ token: String) -> String {
            token.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        }
        func isInitial(_ raw: String) -> Bool {
            let trimmed = raw.trimmingCharacters(in: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".")).inverted)
            guard !trimmed.isEmpty else { return false }
            if trimmed.contains(".") {
                let parts = trimmed.split(separator: ".")
                return !parts.isEmpty && parts.allSatisfy { $0.count == 1 && $0.allSatisfy(\.isLetter) }
            }
            return trimmed.count == 1 && trimmed.allSatisfy(\.isLetter)
        }
        func stripElision(_ token: String) -> String {
            let lower = token.lowercased()
            for prefix in ["d'", "l'", "d\u{2019}", "l\u{2019}"] where lower.hasPrefix(prefix) {
                let rest = String(token.dropFirst(prefix.count))
                if rest.filter(\.isLetter).count >= 2 { return rest }
            }
            return token
        }
        func wordCount(_ tokens: [String]) -> Int {
            tokens.reduce(0) { $0 + $1.split { !$0.isLetter && !$0.isNumber }.count }
        }

        var producer = rawTokens(wine.producer).compactMap { raw -> String? in
            guard !isInitial(raw) else { return nil }
            let t = stripElision(trimPunctuation(raw))
            guard !t.isEmpty, !VinousSearch.genericProducerWords.contains(t.lowercased()) else { return nil }
            return t
        }
        while producer.count > 1,
              leadingArticles.contains(producer[0].lowercased()) || queryTitlePrefixes.contains(producer[0].lowercased()) {
            producer.removeFirst()
        }

        let producerLower = Set(producer.map { $0.lowercased() })
        let nameTokens = rawTokens(wine.name).compactMap { raw -> String? in
            guard !isInitial(raw) else { return nil }
            let t = stripElision(trimPunctuation(raw))
            let lower = t.lowercased()
            guard !t.isEmpty,
                  !queryClassificationWords.contains(lower),
                  !VinousSearch.genericProducerWords.contains(lower),
                  !producerLower.contains(lower) else { return nil }
            return t
        }

        let appellationWords = Set(VinousSearch.words(wine.appellation))
        func isAppellationToken(_ token: String) -> Bool {
            guard !appellationWords.isEmpty else { return false }
            let subs = VinousSearch.words(token)
            return !subs.isEmpty && subs.allSatisfy { appellationWords.contains($0) }
        }

        var cuvee = nameTokens
        if !appellationWords.isEmpty {
            let stripped = cuvee.filter { !isAppellationToken($0) }
            if stripped.contains(where: { !genericCuveeWords.contains($0.lowercased()) && !leadingArticles.contains($0.lowercased()) }) {
                cuvee = stripped
            }
        }
        while cuvee.count > 1, leadingArticles.contains(cuvee[0].lowercased()) {
            cuvee.removeFirst()
        }
        // "Pavillon Rouge du (Château Margaux)": don't leave the "du" hanging once the producer is gone.
        while cuvee.count > 1, let last = cuvee.last, leadingArticles.contains(last.lowercased()) {
            cuvee.removeLast()
        }
        if cuvee.count == 1, leadingArticles.contains(cuvee[0].lowercased()) { cuvee = [] }

        var p = producer
        var c = cuvee
        if wordCount(p + c) > 4 {
            let grapeWords = Set(wine.grapes.flatMap { VinousSearch.words($0) })
            let trimmedC = c.filter { token in
                let subs = VinousSearch.words(token)
                let isGrape = !grapeWords.isEmpty && !subs.isEmpty && subs.allSatisfy { grapeWords.contains($0) }
                return !isAppellationToken(token) && !isGrape
            }
            if !trimmedC.isEmpty { c = trimmedC }
        }
        // Too long: drop plain words (colours, "cuvée", "réserve") first, then trim from the end, so the
        // cuvée's own name ("Cuvée de Réserve", "Pavillon Rouge") is what's kept.
        if wordCount(p + c) > 4 {
            let distinctive = c.filter { !genericCuveeWords.contains($0.lowercased()) }
            if distinctive.contains(where: { !leadingArticles.contains($0.lowercased()) }) {
                c = distinctive
                while c.count > 1, leadingArticles.contains(c[0].lowercased()) { c.removeFirst() }
                while c.count > 1, let last = c.last, leadingArticles.contains(last.lowercased()) { c.removeLast() }
            }
        }
        while wordCount(p + c) > 4, c.count > 1 {
            // A hyphenated village name in front ("Puligny-Montrachet Les Pucelles") goes first;
            // otherwise trim from the end so the cuvée's own name is kept.
            if c[0].contains("-") {
                c.removeFirst()
                while c.count > 1, leadingArticles.contains(c[0].lowercased()) { c.removeFirst() }
            } else {
                c.removeLast()
                while c.count > 1, let last = c.last, leadingArticles.contains(last.lowercased()) { c.removeLast() }
            }
        }
        while wordCount(p + c) > 4, p.count > 1 {
            p.removeFirst()
            while p.count > 1, leadingArticles.contains(p[0].lowercased()) { p.removeFirst() }
        }

        let primary: String
        if !p.isEmpty && !c.isEmpty {
            primary = (p + c).joined(separator: " ")
        } else if c.isEmpty && p.count == 1 {
            let rawP = rawTokens(wine.producer).map(trimPunctuation).filter { !$0.isEmpty }
            primary = rawP.prefix(4).joined(separator: " ")
        } else {
            primary = (p.isEmpty ? c : p).prefix(4).joined(separator: " ")
        }

        let cuveeHasDistinctive = c.contains { token in
            let lower = token.lowercased()
            return token.count >= 5 && !genericCuveeWords.contains(lower) && !leadingArticles.contains(lower) && !isAppellationToken(token)
        } || (c.count >= 3 && c.contains { !genericCuveeWords.contains($0.lowercased()) && !leadingArticles.contains($0.lowercased()) && !isAppellationToken($0) })

        let secondary: String
        if cuveeHasDistinctive, c.joined(separator: " ").count >= 5 {
            secondary = c.joined(separator: " ")
        } else if !p.isEmpty, p.joined(separator: " ").count >= 4 {
            secondary = p.joined(separator: " ")
        } else {
            secondary = ""
        }

        var out: [String] = []
        for q in [primary, secondary] where q.count >= 3 {
            if !out.contains(where: { $0.caseInsensitiveCompare(q) == .orderedSame }) { out.append(q) }
        }
        return out
    }

    static func directListings(for wine: WineDetails) async -> [Listing] {
        let queries = queries(for: wine)
        guard !queries.isEmpty else { return [] }
        var activeShops: [(name: String, domain: String)] = []
        for shop in directShops {
            if !(await circuitBreaker.isOpen(shop.domain)) {
                activeShops.append(shop)
            }
        }
        return await collectListings(from: activeShops) { shop in
            await withTaskGroup(of: [Listing].self) { inner in
                for q in queries {
                    inner.addTask { (try? await suggest(shop: shop, query: q)) ?? [] }
                }
                var out: [Listing] = []
                var seen: Set<String> = []
                for await found in inner {
                    for l in found where seen.insert(l.url).inserted { out.append(l) }
                }
                return out
            }
        }
    }

    /// Runs per-shop fetches in parallel and cancels stragglers once `softDeadline` passes with enough shops answered.
    static func collectListings(
        from shops: [(name: String, domain: String)],
        softDeadline: Duration = .milliseconds(3500),
        minResponsesForDeadline: Int = 3,
        fetch: @escaping @Sendable ((name: String, domain: String)) async -> [Listing]
    ) async -> [Listing] {
        guard !shops.isEmpty else { return [] }
        enum Event: Sendable {
            case shop([Listing])
            case deadline
        }
        return await withTaskGroup(of: Event.self) { group in
            for shop in shops {
                group.addTask { .shop(await fetch(shop)) }
            }
            if shops.count > minResponsesForDeadline {
                group.addTask {
                    try? await Task.sleep(for: softDeadline)
                    return .deadline
                }
            }
            var all: [Listing] = []
            var seenURLs: Set<String> = []
            var responded = 0
            var deadlinePassed = false
            for await event in group {
                switch event {
                case .shop(let found):
                    for l in found where seenURLs.insert(l.url).inserted { all.append(l) }
                    responded += 1
                    if responded == shops.count || (deadlinePassed && responded >= minResponsesForDeadline) {
                        group.cancelAll()
                        return all
                    }
                case .deadline:
                    deadlinePassed = true
                    if responded >= minResponsesForDeadline {
                        group.cancelAll()
                        return all
                    }
                }
            }
            return all
        }
    }

    private static func suggest(shop: (name: String, domain: String), query: String) async throws -> [Listing] {
        var c = URLComponents(string: "https://\(shop.domain)/search/suggest.json")!
        c.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "resources[type]", value: "product"),
            URLQueryItem(name: "resources[limit]", value: "10"),
            URLQueryItem(name: "resources[options][unavailable_products]", value: "last"),
            URLQueryItem(name: "resources[options][fields]", value: "title,variants.title,vendor")
        ]
        var request = URLRequest(url: c.url!, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(safariUserAgent, forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        }
        guard let http = response as? HTTPURLResponse else { return [] }
        switch http.statusCode {
        case 200:
            await circuitBreaker.recordSuccess(shop.domain)
            return listings(from: data, shop: shop)
        case 429, 500...599:
            await circuitBreaker.recordFailure(shop.domain)
            return []
        default:
            return []
        }
    }

    /// Reads a shop's search answer, keeping products that are in stock.
    static func listings(from data: Data, shop: (name: String, domain: String)) -> [Listing] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let products = ((root["resources"] as? [String: Any])?["results"] as? [String: Any])?["products"] as? [[String: Any]]
        else { return [] }
        return products.compactMap { p in
            guard p["available"] as? Bool != false, let title = p["title"] as? String,
                  let price = Double("\(p["price"] ?? "")") ?? (p["price"] as? NSNumber)?.doubleValue, price > 0 else { return nil }
            var path = p["url"] as? String ?? ""
            if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
            let url = path.hasPrefix("http") ? path : "https://\(shop.domain)\(path)"
            let vendor = (p["vendor"] as? String ?? "").replacingOccurrences(of: "\u{a0}", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            let productType = (p["product_type"] as? String ?? "").replacingOccurrences(of: "\u{a0}", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawSlug = URL(string: url)?.lastPathComponent ?? ""
            let slug = rawSlug == "/" ? "" : rawSlug
            return Listing(store: shop.name, title: title.replacingOccurrences(of: "\u{a0}", with: " "), price: price, url: url,
                           vendor: vendor, productType: productType, slug: slug)
        }
    }

    /// Drops listings that share no folded core producer or cuvée token with the wine.
    static func preFilter(_ listings: [Listing], for wine: WineDetails) -> [Listing] {
        guard !listings.isEmpty else { return [] }
        let yearRegex = #"\b(18|19|20)\d\d\b"#
        func cleanWords(_ text: String) -> [String] {
            let noYears = text.replacingOccurrences(of: yearRegex, with: "", options: .regularExpression)
            return VinousSearch.words(noYears).filter { $0.count >= 3 && !$0.allSatisfy(\.isNumber) }
        }
        let producerCore = cleanWords(wine.producer).filter {
            !VinousSearch.genericProducerWords.contains($0)
                && !queryTitlePrefixes.contains($0)
                && !preFilterStopWords.contains($0)
        }
        let nameCore = cleanWords(wine.name).filter {
            !VinousSearch.genericProducerWords.contains($0)
                && !queryClassificationWords.contains($0)
                && !genericCuveeWords.contains($0)
                && !preFilterStopWords.contains($0)
        }
        var core = Set(producerCore + nameCore)
        if core.isEmpty {
            core = Set(cleanWords(wine.producer) + cleanWords(wine.name))
        }
        guard !core.isEmpty else { return listings }
        return listings.filter { listing in
            let haystack = Set(VinousSearch.words([listing.title, listing.vendor, listing.slug].joined(separator: " ")))
            return !haystack.isDisjoint(with: core)
        }
    }

    /// Compact prompt line for Claude, adding vendor, product type, or URL slug only when non-redundant.
    static func promptLine(_ listing: Listing, index: Int) -> String {
        let titleWords = Set(VinousSearch.words(listing.title))
        var meta: [String] = []

        if !listing.vendor.isEmpty,
           listing.vendor.caseInsensitiveCompare(listing.store) != .orderedSame {
            let vendorWords = VinousSearch.words(listing.vendor)
            if vendorWords.contains(where: { !titleWords.contains($0) && !VinousSearch.genericProducerWords.contains($0) }) {
                meta.append("vendor: \(listing.vendor)")
            }
        }

        if !listing.productType.isEmpty {
            let typeWords = VinousSearch.words(listing.productType).filter { $0 != "wine" && $0 != "wines" }
            if typeWords.contains(where: { !titleWords.contains($0) }) {
                meta.append("type: \(listing.productType)")
            }
        }

        if !listing.slug.isEmpty, listing.slug.contains(where: \.isLetter) {
            let slugWords = VinousSearch.words(listing.slug)
            let hasExtraWord = slugWords.contains { word in
                word.count >= 2 && word.allSatisfy(\.isLetter) && !titleWords.contains(word)
            }
            if hasExtraWord {
                meta.append("slug: \(listing.slug)")
            }
        }

        let extra = meta.isEmpty ? "" : " [\(meta.joined(separator: "; "))]"
        return "\(index). \(listing.store): \(listing.title)\(extra) | $\(listing.price)"
    }

    /// Claude picks the shop listings that are this exact wine.
    private static func pick(from listings: [Listing], wine: WineDetails) async throws -> [StoreOffer] {
        let filtered = preFilter(listings, for: wine)
        guard !filtered.isEmpty else { return [] }
        let pool = Array(filtered.prefix(120))
        let list = pool.enumerated().map { promptLine($1, index: $0) }.joined(separator: "\n")
        let system = """
        You match a wine to listings from wine shops' own websites. Shop searches return many unrelated wines; keep only listings of exactly the wine described: the same producer and the same cuvée, vineyard or appellation, and colour. A producer's other wines don't count (for example a Reserva and a Gran Reserva, or a red and a white, are different wines). Any vintage of the right wine counts.
        Listings may include [vendor / type / slug] metadata; use it to catch colour, producer or cuvée mismatches (for example "blanco" in the slug), but take the vintage from the title.
        For each match give its number, its vintage as shown ("NV" if it has none and is non-vintage, empty if not shown) and its bottle size ("750ml" unless the title says otherwise, e.g. "1.5L" or "375ml"). Leave out gift sets, packs and verticals.
        """
        let schema: [String: Any] = [
            "type": "object",
            "properties": ["matches": ["type": "array", "items": [
                "type": "object",
                "properties": ["index": ["type": "integer"], "vintage": ["type": "string"], "bottleSize": ["type": "string"]],
                "required": ["index", "vintage", "bottleSize"],
                "additionalProperties": false
            ]]],
            "required": ["matches"],
            "additionalProperties": false
        ]
        struct Matches: Decodable {
            struct Match: Decodable { var index: Int; var vintage: String; var bottleSize: String }
            var matches: [Match]
        }
        let answer = try await Claude.structured(Matches.self, model: Claude.sonnet, system: system,
                                                 content: [["type": "text", "text": "The wine:\n\(wine.fullDescription)\n\nListings:\n\(list)"]],
                                                 schema: schema, effort: "low", maxTokens: 4000)
        return offers(from: answer.matches.map { ($0.index, $0.vintage, $0.bottleSize) }, listings: pool)
    }

    static func offers(from matches: [(index: Int, vintage: String, bottleSize: String)], listings: [Listing]) -> [StoreOffer] {
        matches.compactMap { m in
            guard listings.indices.contains(m.index) else { return nil }
            let l = listings[m.index]
            return StoreOffer(store: l.store, price: l.price, vintage: m.vintage,
                              bottleSize: m.bottleSize.isEmpty ? "750ml" : m.bottleSize, url: l.url)
        }
    }

    // MARK: - The other shops on the list

    private static func searchOtherShops(_ wine: WineDetails) async throws -> PriceReport {
        let names = searchedShops.map(\.name).joined(separator: ", ")
        let system = """
        You check retail wine prices for a shopper in Manhattan. Search these shops' websites for the given wine: \(names).

        Rules:
        - Only include prices you actually saw on these shops' pages or in search results from them. Never estimate or invent a price.
        - Only the exact wine: same producer and same cuvée, vineyard or appellation. Prefer the exact vintage; you may include other vintages, marked with their year.
        - Prices in US dollars for one bottle, before tax. Note the bottle size if it isn't 750ml.
        - "note" is one short plain sentence, e.g. "Only two shops list the 2019." Empty if nothing worth saying.

        Finish your answer with only this JSON object and nothing after it:
        {"offers":[{"store":"","price":0,"vintage":"","bottleSize":"750ml","url":""}],"low":null,"high":null,"typical":null,"note":""}
        """
        let prompt = "Find current prices at these shops for: \(wine.searchName)" +
            (wine.appellation.isEmpty ? "" : " (\(wine.appellation), \(wine.country))")
        return try await Claude.searchThenAnswer(PriceReport.self, system: system, prompt: prompt,
                                                 allowedDomains: searchedShops.map(\.domain), maxSearches: 5, effort: "low")
    }

    /// Fills in missing figures from the offers and drops anything that isn't a real price.
    /// The bottle size an offer is for, in ml ("1.5L", "Magnum", "375ml"); nil when it doesn't say.
    static func millilitres(_ text: String) -> Int? {
        let t = text.lowercased().replacingOccurrences(of: " ", with: "")
        if t.isEmpty { return nil }
        if t.contains("magnum") { return 1500 }
        if t.contains("half") { return 375 }
        guard let r = t.range(of: #"[0-9]{1,5}(\.[0-9]{1,3})?"#, options: .regularExpression), let n = Double(t[r]),
              n.isFinite, n > 0 else { return nil }
        let ml: Double
        if t.contains("ml") { ml = n }
        else if t.contains("cl") { ml = n * 10 }
        else if t.contains("l") { ml = n * 1000 }
        else { ml = n > 20 ? n : n * 1000 }
        // Only real bottle sizes (a split to a Nebuchadnezzar).
        guard (50...30_000).contains(ml) else { return nil }
        return Int(ml)
    }

    /// Fills in missing figures from the offers and drops anything that isn't a real price. The low, high and
    /// typical prices only ever come from this bottle size and vintage: other sizes or years are listed but
    /// never set the price (a magnum isn't "overpriced" next to a 750ml).
    static func tidy(_ report: PriceReport, vintage: Int?, bottleML: Int = 750) -> PriceReport {
        var r = report
        r.offers = r.offers.filter { offer in
            guard offer.price > 0, !offer.store.isEmpty else { return false }
            // Links only to real web pages.
            if !offer.url.isEmpty {
                guard let url = URL(string: offer.url), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
            }
            return true
        }.sorted { $0.price < $1.price }
        let comparable = r.offers.filter { offer in
            let sameYear = vintage.map { offer.vintage.range(of: "\\b\($0)\\b", options: .regularExpression) != nil }
                ?? (offer.vintage.isEmpty || offer.vintage.lowercased().contains("nv"))
            let sameSize = (millilitres(offer.bottleSize) ?? 750) == bottleML
            return sameYear && sameSize
        }
        let pool = comparable.map(\.price).sorted()
        // Figures Claude gave are replaced by ones worked out from comparable offers only.
        r.low = pool.first
        r.high = pool.last
        if pool.isEmpty {
            r.typical = nil
            if !r.offers.isEmpty && r.note.isEmpty {
                r.note = "No shop lists this exact bottle and year, so there's no typical price; other sizes or years are listed."
            }
        } else if pool.count % 2 == 1 {
            r.typical = pool[pool.count / 2]
        } else {
            r.typical = (pool[pool.count / 2 - 1] + pool[pool.count / 2]) / 2
        }
        return r
    }

    /// Wine-Searcher's page for this wine, set to New York.
    static func wineSearcherURL(_ wine: WineDetails) -> URL? {
        let name = wine.nameWithoutVintage
            .folding(options: .diacriticInsensitive, locale: .init(identifier: "en_GB"))
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "+")
        guard !name.isEmpty else { return nil }
        let vintage = wine.vintage.map(String.init) ?? "1"
        return URL(string: "https://www.wine-searcher.com/find/\(name)/\(vintage)/usa-ny")
    }

    /// Vivino's search for this wine (opens the Vivino app if it's installed).
    static func vivinoURL(_ wine: WineDetails) -> URL? {
        var c = URLComponents(string: "https://www.vivino.com/search/wines")
        c?.queryItems = [URLQueryItem(name: "q", value: wine.searchName)]
        return c?.url
    }
}
