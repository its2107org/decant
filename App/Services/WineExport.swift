import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// Every wine, in the cellar or tasted, as a spreadsheet to keep or open elsewhere.
struct WineExport: Transferable {
    let csv: String
    let fileName: String

    @MainActor
    init(_ wines: [Wine], on date: Date = .now) {
        csv = Self.spreadsheet(wines)
        fileName = "Decant wines \(Self.day(date)).csv"
    }

    static var transferRepresentation: some TransferRepresentation {
        // The mark at the front tells Excel the accents are written the modern way.
        DataRepresentation(exportedContentType: .commaSeparatedText) { Data("\u{FEFF}\($0.csv)".utf8) }
            .suggestedFileName { $0.fileName }
    }

    static let headings = [
        "Where", "Producer", "Wine", "Vintage", "Style", "Grapes", "Country", "Region", "Subregion", "Appellation",
        "Classification", "Alcohol %", "Bottle size (ml)", "Bottles", "Price paid", "Bought from", "Bought on",
        "Drunk on", "My score", "My notes", "Vinous score", "Vinous critic", "Vinous drinking window",
        "Vinous vintage", "Vinous link", "New York price", "Price checked on", "Added on"
    ]

    /// Cellar first, then tasted, each by producer, wine and vintage.
    @MainActor
    static func spreadsheet(_ wines: [Wine]) -> String {
        let sorted = wines.sorted { a, b in
            if a.status != b.status { return a.status == .cellar }
            let byName = "\(a.producer) \(a.name)".localizedStandardCompare("\(b.producer) \(b.name)")
            return byName == .orderedSame ? (a.vintage ?? 0) < (b.vintage ?? 0) : byName == .orderedAscending
        }
        return ([headings] + sorted.map(row)).map { $0.map(field).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }

    @MainActor
    private static func row(_ w: Wine) -> [String] {
        [
            w.status == .cellar ? "Cellar" : "Tasted", w.producer, w.name, w.vintageText, w.style.label,
            w.grapes.joined(separator: ", "), w.country, w.region, w.subregion, w.appellation,
            w.classification, number(w.abv), String(w.bottleSizeML), String(w.bottles), number(w.pricePaid), w.boughtFrom,
            w.boughtOn.map(day) ?? "", w.drankOn.map(day) ?? "", w.myScore.map(String.init) ?? "", w.notes,
            w.vinousScore, w.vinousCritic, w.vinousDrinkWindow, w.vinousVintage, w.vinousURL,
            number(w.nycTypical), w.nycCheckedAt.map(day) ?? "", day(w.createdAt)
        ]
    }

    /// Quotes anything with a comma, quote or new line in it, so it stays in its own box.
    private static func field(_ text: String) -> String {
        guard text.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func number(_ value: Double?) -> String {
        guard let value else { return "" }
        return value == value.rounded() ? String(format: "%.0f", value) : String(format: "%.2f", value)
    }

    /// 2026-12-22, which every spreadsheet reads as a date.
    private static func day(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
