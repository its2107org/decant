import SwiftData
import SwiftUI
import UIKit

/// One wine being looked up: the label reading, New York prices and the Vinous score.
/// Used by the Scan tab and when adding a wine.
@MainActor
@Observable
final class WineLookup {
    enum Phase: Equatable {
        case reading
        case read
        case failed(String)
    }

    enum Step<Value: Equatable>: Equatable {
        case idle
        case working
        case done(Value)
        case failed(String)

        var value: Value? {
            switch self {
            case .done(let v): return v
            default: return nil
            }
        }
        var isWorking: Bool { self == .working }
    }

    var photo: UIImage?
    var typed: String?
    var phase: Phase = .reading
    var details: WineDetails?
    var prices: Step<PriceReport> = .idle
    var vinous: Step<VinousReview> = .idle
    /// The wine saved from this lookup, if the owner saved before prices or Vinous came back.
    /// Late results are added to it, so saving early never loses them.
    private(set) var savedWine: Wine?

    init(photo: UIImage) { self.photo = photo }
    init(typed: String) { self.typed = typed }

    /// For screenshots and the self-check.
    init(details: WineDetails, prices: PriceReport?, vinous: VinousReview?) {
        self.details = details
        self.phase = .read
        if let prices { self.prices = .done(prices) }
        if let vinous { self.vinous = .done(vinous) }
    }

    func read() async {
        phase = .reading
        do {
            let result: WineDetails
            if let photo {
                result = try await LabelReader.read(photo: photo)
            } else {
                result = try await LabelReader.read(description: typed ?? "")
            }
            guard result.identified, !(result.producer.isEmpty && result.name.isEmpty) else {
                phase = .failed("Couldn't tell which wine this is. Try a sharper photo of the front label.")
                return
            }
            details = result
            phase = .read
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func checkPrices() async {
        guard let details else { return }
        prices = .working
        do {
            let report = try await PriceChecker.check(details)
            prices = .done(report)
            if let savedWine = liveSavedWine {
                savedWine.applyPrices(report)
                try? savedWine.modelContext?.save()
            }
        } catch {
            prices = .failed(error.localizedDescription)
        }
    }

    func lookUpVinous() async {
        guard let details else { return }
        vinous = .working
        do {
            let review = try await Vinous.lookup(details)
            vinous = .done(review)
            // Never over a score the owner has since picked by hand.
            if let savedWine = liveSavedWine, review.found, savedWine.vinousScore.isEmpty {
                savedWine.applyVinous(review)
                try? savedWine.modelContext?.save()
            }
        } catch {
            vinous = .failed(error.localizedDescription)
        }
    }

    /// Reads the label, then fetches prices and the Vinous score side by side.
    func runAll(prices wantPrices: Bool) async {
        await read()
        guard phase == .read else { return }
        await withTaskGroup(of: Void.self) { group in
            if wantPrices { group.addTask { await self.checkPrices() } }
            group.addTask { await self.lookUpVinous() }
        }
    }

    /// Makes a wine record from this lookup.
    func makeWine(status: WineStatus) -> Wine {
        let wine = Wine(status: status)
        if let details { wine.apply(details) }
        if let photo { wine.labelPhoto = LabelReader.thumbnail(photo) }
        if let p = prices.value { wine.applyPrices(p) }
        if let v = vinous.value, v.found { wine.applyVinous(v) }
        if status == .tasted { wine.drankOn = Date() }
        return wine
    }

    /// The Scan screen saved this lookup's wine; results that arrive later are added to it.
    func markSaved(_ wine: Wine) {
        savedWine = wine
        savedKey = wine.identityKey
    }

    /// Which bottle the saved wine was when it was saved: results go to it only while it still is.
    private var savedKey: String?

    /// A score picked by hand on Vinous: shown here and added to the saved wine.
    func setVinous(_ review: VinousReview) {
        vinous = .done(review)
        if let wine = liveSavedWine, review.found {
            wine.applyVinous(review)
            try? wine.modelContext?.save()
        }
    }

    /// The saved wine, unless it has since been deleted.
    private var liveSavedWine: Wine? {
        guard let savedWine, !savedWine.isDeleted, savedWine.modelContext != nil,
              savedWine.identityKey == savedKey else { return nil }
        return savedWine
    }
}
