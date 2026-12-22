import Foundation
import SwiftData
import UIKit

/// Checks run on the build machine (started with -DecantSelfTest). They cover the parts that
/// don't need Claude: reading Claude's answers, price maths, links and saving wines.
@MainActor
enum SelfTest {
    static func runIfRequested(container: ModelContainer) async {
        guard ProcessInfo.processInfo.arguments.contains("-DecantSelfTest") else { return }
        var results: [[String: Any]] = []
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            results.append(["check": name, "ok": ok, "detail": detail])
        }

        // 1. A label answer in Claude's fixed shape decodes into a wine record.
        let labelJSON = """
        {"identified":true,"producer":"Ridge Vineyards","name":"Monte Bello","vintage":2018,"style":"red",
         "grapes":["Cabernet Sauvignon","Merlot"],"country":"USA","region":"California","subregion":"",
         "appellation":"Santa Cruz Mountains","classification":"","abv":13.4,"bottleSizeML":null,"labelText":"RIDGE"}
        """
        let details = try? JSONDecoder().decode(WineDetails.self, from: Data(labelJSON.utf8))
        check("label answer decodes", details?.producer == "Ridge Vineyards" && details?.vintage == 2018 && details?.bottleSizeML == nil)
        check("search name", details?.searchName == "Ridge Vineyards Monte Bello 2018", details?.searchName ?? "")

        // 2. The JSON at the end of a searched answer is found, even after text with braces in it.
        let searched = """
        I checked several shops {including Astor}. Here is what I found.
        {"offers":[{"store":"Astor Wines","price":249.99,"vintage":"2018","bottleSize":"750ml","url":"https://www.astorwines.com/x"},
        {"store":"Flatiron Wines","price":0,"vintage":"2018","bottleSize":"750ml","url":""},
        {"store":"Morrell","price":265,"vintage":"2017","bottleSize":"750ml","url":"https://morrellwine.com/y"},
        {"store":"Sherry-Lehmann","price":275,"vintage":"2018","bottleSize":"750ml","url":"https://sherry-lehmann.com/z"}],
        "low":null,"high":null,"typical":null,"note":"Note with a brace } inside."}
        """
        let data = Claude.lastJSONObject(in: searched)
        let raw = data.flatMap { try? JSONDecoder().decode(PriceReport.self, from: $0) }
        check("price answer found and decodes", raw?.offers.count == 4)
        if let raw {
            let report = PriceChecker.tidy(raw, vintage: 2018)
            check("tidy drops zero prices", report.offers.count == 3)
            check("tidy fills range from exact vintage", report.low == 249.99 && report.high == 275, "\(report.low ?? -1)–\(report.high ?? -1)")
            check("verdict good", report.verdict(for: 240) == .good)
            check("verdict high", report.verdict(for: 330) == .high)
        }

        // 3. Scores and links.
        check("score range sorts as middle", Wine.scoreValue("92-94") == 93)
        check("plain score", Wine.scoreValue("96+") == 96)
        if let details {
            let ws = PriceChecker.wineSearcherURL(details)?.absoluteString ?? ""
            check("wine-searcher link", ws == "https://www.wine-searcher.com/find/ridge+vineyards+monte+bello/2018/usa-ny", ws)
            check("vivino link", PriceChecker.vivinoURL(details)?.absoluteString.contains("vivino.com/search/wines?q=Ridge") == true)
        }

        // 3b. Vinous scores for another vintage are flagged and kept out of the list.
        if let details {
            var review = VinousReview(found: true, signedIn: true, score: "91", critic: "Josh Raynolds",
                                      drinkWindow: "", note: "", url: "", vintage: "2016", pageWine: "")
            check("other vintage spotted", !review.isSameVintage(as: details))
            review.vintage = "2018"
            check("same vintage accepted", review.isSameVintage(as: details))
            let w = Wine(status: .cellar)
            w.apply(details)
            w.applyVinous(VinousReview(found: true, signedIn: true, score: "91", critic: "", drinkWindow: "",
                                       note: "", url: "", vintage: "2016", pageWine: ""))
            check("other vintage kept out of list", w.vinousIsOtherVintage && w.listVinousScore.isEmpty)
            w.clearVinous()
            check("wrong match cleared", w.vinousScore.isEmpty && w.vinousCheckedAt != nil)
            check("description names the wine", details.fullDescription.contains("Santa Cruz Mountains"))
        }

        // 3d. The spreadsheet of every wine keeps awkward text in its own box.
        if let details {
            let cellar = Wine(status: .cellar)
            cellar.apply(details)
            cellar.pricePaid = 249.99
            let tasted = Wine(status: .tasted)
            tasted.producer = "Château \"X\", Pauillac"
            tasted.notes = "- Cherry, spice\nLong finish"
            tasted.myScore = 93
            let lines = WineExport.spreadsheet([tasted, cellar]).components(separatedBy: "\r\n")
            check("export has a line for each wine", lines.count == 4 && lines.last == "", "\(lines.count)")
            check("export puts the cellar first", lines[1].hasPrefix("Cellar,Ridge Vineyards,Monte Bello,2018,Red,\"Cabernet Sauvignon, Merlot\",USA"), lines[1])
            check("export keeps price and size", lines[1].contains(",13.40,750,1,249.99,"), lines[1])
            check("export quotes commas, quotes and new lines", lines[2].hasPrefix("Tasted,\"Château \"\"X\"\", Pauillac\",") && lines[2].contains(",750,,,") && lines[2].contains(",93,\"'- Cherry, spice\nLong finish\","), lines[2])
        }

        // 3c. Vinous search: real answers from Vinous, matched to bottles.
        func bottle(_ producer: String, _ name: String, _ vintage: Int?, style: String = "red") -> WineDetails {
            WineDetails(identified: true, producer: producer, name: name, vintage: vintage, style: style, grapes: [],
                        country: "", region: "", subregion: "", appellation: "", classification: "", abv: nil,
                        bottleSizeML: nil, labelText: "")
        }
        let evesham = bottle("Evesham Wood", "Willamette Valley Pinot Noir", 2024)
        let eveshamResults = VinousSearch.entries(from: VinousFixtures.evesham2024)
        check("vinous results read", eveshamResults.count == 3, "\(eveshamResults.count)")
        let eveshamMatch = VinousSearch.exactMatches(eveshamResults, wine: evesham)
        check("evesham 2024 matched", eveshamMatch.count == 1 && eveshamMatch.first?.slug == "evesham-wood-2024-pinot-noir-willamette-valley",
              eveshamMatch.map(\.slug).joined(separator: ","))
        if let e = VinousSearch.bestReview(eveshamMatch) {
            let r = e.review(signedIn: false)
            check("evesham review details", r.critic == "Eric Guido" && r.drinkWindow == "2026-2030" && r.vintage == "2024"
                  && r.url == "https://vinous.com/wines/evesham-wood-2024-pinot-noir-willamette-valley" && !r.found,
                  "\(r.critic) \(r.drinkWindow) \(r.vintage) \(r.url) \(r.found)")
        } else {
            check("evesham review details", false)
        }
        check("evesham search terms", VinousSearch.terms(for: evesham) == ["Evesham Wood Willamette Valley Pinot Noir", "Evesham Wood", "Willamette Valley Pinot Noir"],
              VinousSearch.terms(for: evesham).joined(separator: " | "))
        check("other evesham wines not matched",
              VinousSearch.exactMatches(eveshamResults, wine: bottle("Evesham Wood", "Pinot Noir", 2024)).isEmpty)
        check("evesham vineyard is the same producer",
              VinousSearch.key(producer: "Evesham Wood Vineyard", wine: "Pinot Noir Willamette Valley") == eveshamMatch.first?.key)

        let ridge = VinousSearch.entries(from: VinousFixtures.ridge2018)
        let monteBello = VinousSearch.exactMatches(ridge, wine: bottle("Ridge", "Monte Bello", 2018))
        check("ridge monte bello, not the chardonnay", monteBello.count == 3 && !monteBello.contains { $0.wine.contains("Chardonnay") },
              monteBello.map(\.wine).joined(separator: ","))
        check("ridge full name matches too", VinousSearch.exactMatches(ridge, wine: bottle("Ridge Vineyards", "Monte Bello", 2018)).count == 3)

        let margaux = VinousSearch.key(producer: "Château Margaux", wine: "Château Margaux")
        check("margaux grand vin", VinousSearch.key(producer: "Chateau Margaux", wine: "") == margaux
              && VinousSearch.key(producer: "Château Margaux", wine: "Grand Vin") == margaux
              && VinousSearch.key(producer: "Château Margaux", wine: "Pavillon Rouge de Margaux") != margaux)

        let bollinger = VinousSearch.entries(from: VinousFixtures.bollingerNV)
        let special = VinousSearch.exactMatches(bollinger, wine: bottle("Bollinger", "Special Cuvée Brut", nil, style: "sparkling"))
        check("bollinger NV spellings", special.count >= 5 && !special.contains { $0.wine.contains("007") } && special.allSatisfy { $0.vintage == 0 },
              special.map(\.wine).joined(separator: ","))
        check("NV review label", special.first?.review(signedIn: true).vintage == "NV")

        let lopez = bottle("R. López de Heredia", "Viña Tondonia Reserva", 2012)
        let lopezTerms = VinousSearch.terms(for: lopez)
        check("short search when a label word is missing", lopezTerms.contains("López de Heredia") && lopezTerms.first == "R. López de Heredia Viña Tondonia Reserva",
              lopezTerms.joined(separator: " | "))
        check("lopez left for Claude to decide", VinousSearch.exactMatches(VinousSearch.entries(from: VinousFixtures.lopez2012), wine: lopez).isEmpty)
        let leflaive = VinousSearch.entries(from: VinousFixtures.leflaive2019)
        check("leflaive left for Claude to decide",
              VinousSearch.exactMatches(leflaive, wine: bottle("Domaine Leflaive", "Puligny-Montrachet Les Pucelles 1er Cru", 2019)).isEmpty
              && leflaive.count >= 10)

        check("vinous scores", VinousSearch.scoreText(NSNumber(value: 92)) == "92" && VinousSearch.scoreText("92-94") == "92-94"
              && VinousSearch.scoreText("00").isEmpty && VinousSearch.scoreText(NSNumber(value: 0)).isEmpty && VinousSearch.scoreText(nil).isEmpty)
        if let first = eveshamResults.first {
            var newer = first; newer.score = "93"; newer.reviewDate = "2026-08-01"
            var older = first; older.score = "91"; older.reviewDate = "2025-01-01"
            var unscored = first; unscored.score = ""; unscored.reviewDate = "2026-09-01"
            check("newest scored review", VinousSearch.bestReview([older, unscored, newer])?.score == "93")
        }
        check("vinous search page link", Vinous.searchURL(for: evesham).absoluteString.contains("term=Evesham%20Wood%20Willamette"),
              Vinous.searchURL(for: evesham).absoluteString)

        // 3d. Several reviews of one wine: all listed, average as the score. Search tab helpers.
        check("average of scores", VinousReview.average(["93", "91"]) == "92" && VinousReview.average(["96", "94-96"]) == "95.5"
              && VinousReview.average(["92+"]) == "92+" && VinousReview.average([]).isEmpty,
              VinousReview.average(["96", "94-96"]))
        if let first = eveshamResults.last {
            var a = first; a.score = "93"; a.critic = "Eric Guido"; a.reviewDate = "2026-07-14"; a.articleDate = "July 2026"
            var b = first; b.id += 1; b.score = "90"; b.critic = "Josh Raynolds"; b.reviewDate = "2025-03-01"; b.articleDate = "March 2025"
            let both = VinousSearch.combined([b, a], signedIn: true)
            check("all reviews listed with average", both?.reviews.count == 2 && both?.score == "91.5"
                  && both?.reviews.first?.critic == "Eric Guido" && both?.critic == "Average of 2 critics",
                  "\(both?.score ?? "") \(both?.critic ?? "") \(both?.reviews.count ?? 0)")
            var barrel = a; barrel.id += 2; barrel.score = "90-92"; barrel.reviewDate = "2025-01-01"; barrel.articleDate = "January 2025"
            let sameCritic = VinousSearch.combined([barrel, a], signedIn: true)
            check("same critic bottled beats barrel", sameCritic?.reviews.count == 2 && sameCritic?.score == "93"
                  && sameCritic?.critic == "Eric Guido (2 tastings)",
                  "\(sameCritic?.score ?? "") \(sameCritic?.critic ?? "")")
            let mixed = VinousSearch.combined([barrel, b, a], signedIn: true)
            check("two critics ignore superseded barrel", mixed?.reviews.count == 3 && mixed?.score == "91.5"
                  && mixed?.critic == "Average of 2 critics",
                  "\(mixed?.score ?? "") \(mixed?.critic ?? "")")
            check("one review stays as it is", VinousSearch.combined([a], signedIn: true)?.score == "93"
                  && VinousSearch.combined([a], signedIn: true)?.reviews.isEmpty == true)
            check("same review twice counted once", VinousSearch.combined([a, a], signedIn: true)?.reviews.isEmpty == true)
            check("results grouped per wine", VinousSearch.grouped(eveshamResults + [b]).count == 3)
            let w = Wine(status: .cellar)
            w.apply(first.details)
            if let both { w.applyVinous(both) }
            check("reviews saved with the wine", w.vinousReviews.count == 2 && w.listVinousScore == "91.5" && w.producer == "Evesham Wood"
                  && w.vintage == 2024 && w.appellation == "Willamette Valley")
        }
        let page = Vinous.review(from: [VinousReviewItem(score: "94", critic: "A", date: "", drinkWindow: "", note: ""),
                                        VinousReviewItem(score: "00", critic: "B", date: "", drinkWindow: "", note: ""),
                                        VinousReviewItem(score: "92", critic: "C", date: "", drinkWindow: "", note: "")],
                                 pageWine: "", vintage: "2018", signedIn: true, usable: true)
        check("page reviews averaged, hidden score skipped", page.found && page.score == "93" && page.reviews.count == 2
              && page.critic == "Average of 2 critics", "\(page.score) \(page.critic)")
        let pageBarrel = Vinous.review(from: [VinousReviewItem(score: "96", critic: "Neal Martin", date: "January 2022", drinkWindow: "", note: ""),
                                              VinousReviewItem(score: "94-96", critic: "Neal Martin", date: "January 2021", drinkWindow: "", note: "")],
                                       pageWine: "", vintage: "2019", signedIn: true, usable: true)
        check("page single critic barrel-to-bottle", pageBarrel.found && pageBarrel.score == "96"
              && pageBarrel.critic == "Neal Martin (2 tastings)" && pageBarrel.reviews.count == 2,
              "\(pageBarrel.score) \(pageBarrel.critic)")
        let mixedCriticsBarrel = VinousReview.headline(from: [
            VinousReviewItem(score: "96", critic: "Neal Martin", date: "January 2022", drinkWindow: "", note: ""),
            VinousReviewItem(score: "92-94", critic: "Antonio Galloni", date: "January 2021", drinkWindow: "", note: "")
        ])
        check("finished score excludes other critic barrel", mixedCriticsBarrel.score == "96" && mixedCriticsBarrel.critic == "Neal Martin",
              "\(mixedCriticsBarrel.score) \(mixedCriticsBarrel.critic)")
        let onlyBarrels = VinousReview.headline(from: [
            VinousReviewItem(score: "94-96", critic: "Neal Martin", date: "January 2021", drinkWindow: "", note: ""),
            VinousReviewItem(score: "92-94", critic: "Antonio Galloni", date: "January 2021", drinkWindow: "", note: "")
        ])
        check("two critics barrel-only still averaged", onlyBarrels.score == "94" && onlyBarrels.critic == "Average of 2 critics",
              "\(onlyBarrels.score) \(onlyBarrels.critic)")
        check("year split from search", VinousSearch.splitYear("evesham wood 2024").term == "evesham wood"
              && VinousSearch.splitYear("evesham wood 2024").vintage == 2024 && VinousSearch.splitYear("monte bello").vintage == nil)
        if let monte = ridge.first {
            check("grapes without percentages", monte.details.grapes.first == "Cabernet Sauvignon", monte.details.grapes.joined(separator: ","))
        }

        // 3e. Price check: real shop search answers read correctly.
        let pj = (name: "PJ Wine", domain: "pjwine.com")
        let pjListings = PriceChecker.listings(from: VinousFixtures.pjTondonia, shop: pj)
        check("shop listings read", pjListings.count == 10 && pjListings[0].title == "Lopez de Heredia Tondonia Reserva Rioja 2012"
              && pjListings[0].price == 43.97 && pjListings[0].url.hasPrefix("https://pjwine.com/products/") && !pjListings[0].url.contains("?"),
              pjListings.first.map { "\($0.title) \($0.price) \($0.url)" } ?? "none")
        let chambers = PriceChecker.listings(from: VinousFixtures.chambersMonteBello, shop: (name: "Chambers Street Wines", domain: "chambersstwines.com"))
        check("sold-out listings left out", !chambers.contains { $0.title.contains("Monte Bello") } && !chambers.isEmpty)
        let zachys = PriceChecker.listings(from: VinousFixtures.zachysTondonia, shop: (name: "Zachys", domain: "zachys.com"))
        let picked = PriceChecker.offers(from: [(index: 0, vintage: "2012", bottleSize: ""), (index: 99, vintage: "", bottleSize: "")], listings: pjListings)
        check("picked listings become offers", picked.count == 1 && picked[0].store == "PJ Wine" && picked[0].bottleSize == "750ml")
        let merged = PriceChecker.merge(picked + picked, [StoreOffer(store: "Astor Wines & Spirits", price: 45, vintage: "2012", bottleSize: "750ml", url: "")])
        check("offers merged without repeats", merged.count == 2)
        let tondoniaQueries = PriceChecker.queries(for: bottle("R. López de Heredia", "Viña Tondonia Reserva", 2012))
        check("shop search words", tondoniaQueries == ["Lopez de Heredia Tondonia", "Tondonia"],
              tondoniaQueries.joined(separator: " | "))
        let angervilleQueries = PriceChecker.queries(for: Demo.angerville)
        check("burgundy shop queries", angervilleQueries == ["Angerville Clos des Ducs", "Clos des Ducs"],
              angervilleQueries.joined(separator: " | "))
        let leflaiveQueries = PriceChecker.queries(for: bottle("Domaine Leflaive", "Puligny-Montrachet Les Pucelles 1er Cru", 2019))
        check("leflaive shop queries", leflaiveQueries == ["Leflaive Pucelles", "Pucelles"],
              leflaiveQueries.joined(separator: " | "))
        check("zachys listings read", zachys.contains { $0.title.contains("(1.5L)") } && zachys.allSatisfy { $0.store == "Zachys" })
        if let blanco = zachys.first(where: { $0.slug.contains("blanco") && !$0.title.localizedCaseInsensitiveContains("blanco") }),
           let red = zachys.first(where: { $0.title.contains("2013 (750ML)") }) {
            let blancoLine = PriceChecker.promptLine(blanco, index: 0)
            let redLine = PriceChecker.promptLine(red, index: 1)
            check("slug exposes blanco mismatch", blancoLine.contains("[slug: rioja-blanco-reserva-tondonia-lopez-de-heredia-2014-1-5l]"), blancoLine)
            check("redundant slug omitted", !redLine.contains("[slug:"), redLine)
        } else {
            check("slug exposes blanco mismatch", false, "fixture missing")
        }
        let metaListing = PriceChecker.Listing(store: "Shop", title: "Monte Bello 2018", price: 245, url: "https://example.com/products/monte-bello-2018",
                                               vendor: "Ridge Vineyards", productType: "Red Wine", slug: "monte-bello-2018")
        let metaLine = PriceChecker.promptLine(metaListing, index: 0)
        check("vendor and type included when non-redundant", metaLine.contains("vendor: Ridge Vineyards") && metaLine.contains("type: Red Wine"), metaLine)
        check("pre-filter drops unrelated noise", PriceChecker.preFilter(chambers, for: bottle("Ridge Vineyards", "Monte Bello", 2018)).isEmpty)
        check("pre-filter keeps matching producer", PriceChecker.preFilter(pjListings, for: lopez).count == 10)
        check("shop lists", PriceChecker.directShops.count == 5 && PriceChecker.searchedShops.count == 14)

        // 3f. Direct shop circuit breaker and soft deadline.
        let breaker = PriceChecker.ShopCircuitBreaker()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        await breaker.recordFailure("slow.example", now: t0)
        let oneFailureSkips = await breaker.isOpen("slow.example", now: t0.addingTimeInterval(1))
        await breaker.recordFailure("slow.example", now: t0)
        let openNow = await breaker.isOpen("slow.example", now: t0.addingTimeInterval(60))
        let closedLater = !(await breaker.isOpen("slow.example", now: t0.addingTimeInterval(121)))
        check("busy shop skipped for 2 min after two refusals", !oneFailureSkips && openNow && closedLater)
        let peters = PriceChecker.queries(for: bottle("Pierre Péters", "Cuvée de Réserve Blanc de Blancs", 2018))
        check("cuvée shop queries keep a real name", !peters.contains("Blancs") && !peters.contains { $0.hasSuffix(" de") || $0.hasSuffix(" du") },
              peters.joined(separator: " | "))
        let pavillon = PriceChecker.queries(for: bottle("Château Margaux", "Pavillon Rouge du Château Margaux", 2019))
        check("no hanging 'du' in shop queries", !pavillon.contains { $0.hasSuffix(" du") || $0.hasSuffix(" de") },
              pavillon.joined(separator: " | "))
        let mockShops = (0..<5).map { (name: "Shop \($0)", domain: "s\($0).example") }
        let start = ContinuousClock.now
        let collected = await PriceChecker.collectListings(from: mockShops, softDeadline: .milliseconds(60), minResponsesForDeadline: 3) { shop in
            if shop.domain == "s3.example" || shop.domain == "s4.example" {
                try? await Task.sleep(for: .seconds(5))
                return []
            }
            return [PriceChecker.Listing(store: shop.name, title: "Wine", price: 50, url: "https://\(shop.domain)/p")]
        }
        let elapsed = ContinuousClock.now - start
        check("soft deadline cancels stragglers", collected.count == 3 && elapsed < .seconds(1), "count=\(collected.count) elapsed=\(elapsed)")

        // 4. The label schema, prompt cache block, and shrunk image payload.
        let required = LabelReader.schema["required"] as? [String] ?? []
        let properties = (LabelReader.schema["properties"] as? [String: Any])?.keys.sorted() ?? []
        check("schema lists every field as required", required.sorted() == properties)
        check("schema serialises", (try? JSONSerialization.data(withJSONObject: LabelReader.schema)) != nil)
        let cached = Claude.cachedSystem("Test prompt")
        let cacheControl = (cached.first?["cache_control"] as? [String: String])?["type"]
        check("system prompt uses ephemeral cache", cached.count == 1 && cached.first?["text"] as? String == "Test prompt" && cacheControl == "ephemeral")
        let bigFormat = UIGraphicsImageRendererFormat.default()
        bigFormat.scale = 1
        let bigImage = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 1800), format: bigFormat).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 2400, height: 1800))
        }
        let preparedImage = LabelReader.prepared(bigImage).flatMap(UIImage.init(data:))
        check("prepared photo shrunk to 1152", preparedImage?.size.width == 1152 && preparedImage?.size.height == 864,
              preparedImage.map { "\($0.size.width)x\($0.size.height)" } ?? "nil")

        // 5. Saving: add to cellar, open one of two bottles, it appears in Tasted.
        let store = try? ModelContainer(for: Wine.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        if let store, let details {
            let context = store.mainContext
            let wine = Wine(status: .cellar)
            wine.apply(details)
            wine.bottles = 2
            context.insert(wine)
            let tasted = wine.tastedCopy()
            wine.bottles -= 1
            tasted.myScore = 95
            context.insert(tasted)
            try? context.save()
            let all = (try? context.fetch(FetchDescriptor<Wine>())) ?? []
            check("open a bottle", all.count == 2 && all.contains { $0.status == .tasted && $0.myScore == 95 }
                  && all.contains { $0.status == .cellar && $0.bottles == 1 })

            // 5b. Deleting one wine on its own, then editing and saving another, works and sticks.
            let deleted = context.deleteOnly(tasted)
            wine.notes = "after delete"
            var savedAfter = true
            do { try context.save() } catch { savedAfter = false }
            let fresh = (try? ModelContext(store).fetch(FetchDescriptor<Wine>())) ?? []
            check("delete on its own, then save", deleted && savedAfter && fresh.count == 1
                  && fresh.first?.notes == "after delete", "\(deleted) \(savedAfter) \(fresh.count)")
        } else {
            check("open a bottle", false, "couldn't make a store")
        }

        let passed = results.allSatisfy { $0["ok"] as? Bool == true }
        let summary: [String: Any] = ["result": passed ? "all passed" : "failed", "checks": results]
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("selftest.json")
        if let out = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: url)
        }
    }
}
