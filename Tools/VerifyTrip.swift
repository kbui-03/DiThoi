import Foundation
import CoreLocation
import CryptoKit
// For the zone and record ids the invitation flow keys off. Nothing here talks
// to CloudKit — `tripID(fromRecordName:)` is string handling, which is exactly
// why it lives in `Model/` where it can be checked.
import CloudKit
// For the day page's proof: the worst text the store accepts, set in the
// book's own typeface and measured. AppKit only for the font, CoreText for
// the setting — the same New York the app's `.serif` design resolves to.
import AppKit
import CoreText

/// Model-layer checks that run on macOS, so the trip maths can be verified
/// without a simulator. See Tools/run-checks.sh.
@main
struct Verify {
    @MainActor
    static func main() async {
        let failures = await run()

        // Before `exit`, not in a `defer` — `exit` doesn't unwind, so a defer
        // here would never run and the scratch would quietly become permanent.
        Storage.discardScratch()

        print(failures == 0 ? "\nALL CHECKS PASSED" : "\n\(failures) CHECK(S) FAILED")
        exit(failures == 0 ? 0 : 1)
    }

    /// Every check, and how many failed.
    ///
    /// Returns a number so that a section can't leave with a bare `return`: it
    /// doesn't compile. Seventeen guards did, from inside `main`. One stamp
    /// missing from the fixture printed FAIL, skipped every check after it, and
    /// the process exited 0. A guard ends in `break section`, which gives up on
    /// its own section and no other.
    @MainActor
    private static func run() async -> Int {
        // Unbuffered, so a crash mid-run still shows which check it died on.
        setbuf(stdout, nil)

        // Everything this process stores goes somewhere disposable. It used to
        // write to `UserDefaults.standard` and to the developer's real
        // ~/Library/Application Support/DiThoi, and it didn't clean all of it
        // up — so a run could be influenced by what the last one left behind,
        // and running the checks changed the machine they ran on.
        Storage.useScratch(named: "dithoi.checks")
        // Named by the types that own them, for the reason `DebugScreen.reset`
        // now is: a second copy of a key is a second thing that can drift.
        Storage.forget(TripStore.storeKey)
        Storage.defaults.removeObject(forKey: RatesService.storeKey)

        let box = LoopbackSyncTransport(named: "checks")
        box.latency = .zero
        box.erase()
        // Built from the fixture rather than from whatever `init` seeds: the app
        // ships with no trip inside it, so a store with nothing to load is a
        // blank trip and there would be nothing here to check.
        let store = TripStore(snapshot: CheckTrip.snapshot(),
                              sync: SyncCoordinator(transport: box))
        var failures = 0
        func check(_ label: String, _ condition: Bool, _ detail: String = "") {
            print("\(condition ? "ok  " : "FAIL") \(label) \(detail)")
            if !condition { failures += 1 }
        }
        func near(_ a: Double, _ b: Double, _ tolerance: Double = 0.005) -> Bool { abs(a - b) < tolerance }
        /// The fields that would let a type be merged, or say somebody had
        /// looked at it. By part of a name, so `readAt` and `lastSeen` are both
        /// caught without anybody having listed them.
        func telltaleFields(of value: Any) -> [String] {
            Mirror(reflecting: value).children.compactMap(\.label).filter { label in
                ["updated", "deleted", "opened", "received", "read", "seen"]
                    .contains { label.lowercased().contains($0) }
            }
        }
        /// No gaps, no overlaps, starting on day 1 — the invariant reflow exists to keep.
        func isContiguous(_ itinerary: ItineraryDocument) -> Bool {
            var cursor = 1
            for segment in itinerary.allSegments {
                if segment.startDay != cursor { return false }
                if segment.endDay <= segment.startDay { return false }
                cursor = segment.endDay
            }
            return true
        }

        print("— defaults —")
        check("home currency is EUR", store.homeCurrency == .eur)
        check("budget is €8,000", store.budget == 8_000)
        check("61 days", store.dayCount == 61)
        check("opens on day 12", store.dayNumber == 12, "got \(store.dayNumber)")
        check("during the trip", store.phase == .during)
        check("current city is Chiang Mai", store.currentCity == "Chiang Mai", "got \(store.currentCity)")
        check("local currency is THB", store.localCurrency == .thb)
        check("trip currencies are THB/VND/KRW", store.tripCurrencies == [.thb, .vnd, .krw])
        let nights = store.legs.reduce(0) { $0 + $1.nights }
        check("nights + 1 == day count", nights + 1 == store.dayCount, "\(nights) nights")
        check("itinerary fits the trip", store.itineraryOverrun == 0)

        print("— rates —")
        check("starts on built-in rates", store.rates.snapshot.source == .builtIn)
        check("built-in disclaimer is honest",
              store.rates.disclaimer.contains("built-in"), "got '\(store.rates.disclaimer)'")
        let euro = store.rates.snapshot.convert(RateSnapshot.builtIn.perEuro(.thb), from: .thb, to: .eur)
        check("THB → EUR converts", near(euro, 1, 0.001), "got \(euro)")
        let roundTrip = store.rates.snapshot.convert(
            store.rates.snapshot.convert(250, from: .eur, to: .krw), from: .krw, to: .eur)
        check("conversion round-trips", near(roundTrip, 250, 0.001), "got \(roundTrip)")

        // The rates arrive from two endpoints nobody here controls — one of
        // them a public npm package republished daily, which cannot be pinned
        // to a version without freezing the rates — and the only validation was
        // `rate > 0`. Everything downstream is load-bearing: the budget
        // forecast, the per-day-by-country lines, and the `amountHome` written
        // into a settlement, which is a real transfer between two people. A rate
        // out by a factor of a thousand has to be refused, not half-applied.
        //
        // This is the integrity control for that dependency, so it is the thing
        // worth checking. The live values on the day it was written all sit well
        // inside the band; the failures it catches are decimal points, lost
        // thousands and an inverted table.
        //
        // One check for each kind of mistake, naming the currencies that got it
        // wrong. It was four per currency, a tenth of the count for one formula.
        func currencies(where wrong: (Currency, Double) -> Bool) -> [String] {
            Currency.allCases.filter { $0 != .eur && wrong($0, RateSnapshot.builtIn.perEuro($0)) }.map(\.code)
        }
        let tooHigh = currencies { RatesService.isPlausible($1 * 1000, for: $0) }
        check("a rate out by a thousand is refused, in every currency", tooHigh.isEmpty,
              tooHigh.joined(separator: " "))
        let tooLow = currencies { RatesService.isPlausible($1 / 1000, for: $0) }
        check("and so is one out by a thousand the other way", tooLow.isEmpty,
              tooLow.joined(separator: " "))
        // Ordinary drift still has to get through, or the app pins itself
        // to the figures it was built with and the disclaimer starts lying.
        let pinned = currencies {
            !RatesService.isPlausible($1 * 1.4, for: $0) || !RatesService.isPlausible($1 * 0.7, for: $0)
        }
        check("but ordinary drift still gets through", pinned.isEmpty, pinned.joined(separator: " "))
        // Forty currencies, so the per-currency facts are a table now. Every
        // case has a row and a built-in anchor, or it formats as its own code
        // and converts one-to-one with the euro.
        check("there are about forty currencies", Currency.allCases.count >= 40,
              "\(Currency.allCases.count)")
        check("every currency has a face",
              Currency.allCases.allSatisfy { Currency.faces[$0] != nil },
              Currency.allCases.filter { Currency.faces[$0] == nil }.map(\.code).joined(separator: " "))
        check("and a built-in rate",
              Currency.allCases.allSatisfy { (RateSnapshot.builtIn.perEuro[$0.code] ?? 0) > 0 },
              Currency.allCases.filter { RateSnapshot.builtIn.perEuro[$0.code] == nil }.map(\.code).joined(separator: " "))
        check("raw values are the lowercase codes the feeds use",
              Currency.allCases.allSatisfy { $0.rawValue == $0.code.lowercased() && $0.code.count == 3 })
        check("no symbol but the US dollar's is a bare $",
              Currency.allCases.filter { $0.symbol == "$" } == [.usd])
        check("a letter symbol is spaced from its number",
              Currency.idr.format(15_000) == "Rp 15,000", Currency.idr.format(15_000))
        check("and a sign isn't", Currency.jpy.format(1_200) == "¥1,200", Currency.jpy.format(1_200))
        check("the home choice reaches every currency, the common three first",
              Array(Currency.homeOptions.prefix(3)) == [.eur, .gbp, .usd]
                  && Set(Currency.homeOptions) == Set(Currency.allCases))

        // One odd minor currency used to stop every rate updating.
        var feed: [String: Double] = [:]
        for currency in Currency.allCases { feed[currency.code] = RateSnapshot.builtIn.perEuro(currency) * 1.1 }
        feed["MMK"] = nil
        feed["LAK"] = RateSnapshot.builtIn.perEuro(.lak) * 1000
        let partial = RatesService.make(from: feed, updatedAt: nil)
        check("a table missing one minor currency still updates the rest",
              partial?.perEuro["JPY"] == feed["JPY"])
        check("and holds the missing one where it was",
              partial.map { abs($0.perEuro(.mmk) - RateSnapshot.builtIn.perEuro(.mmk)) < 0.001 } == true)
        check("and an implausible one too",
              partial.map { abs($0.perEuro(.lak) - RateSnapshot.builtIn.perEuro(.lak)) < 0.001 } == true)
        var noDollar = feed
        noDollar["USD"] = nil
        check("but a table wrong about the majors is refused whole",
              RatesService.make(from: noDollar, updatedAt: nil) == nil)
        // A currency in a bad decade is judged against where it was last.
        let lastPeso = RateSnapshot.builtIn.perEuro(.ars) * 6
        check("a drifting currency is judged against its last rate",
              RatesService.isPlausible(lastPeso * 1.5, for: .ars, previous: lastPeso)
                  && !RatesService.isPlausible(lastPeso * 1.5, for: .ars))
        check("and still refuses a decimal point in the wrong place",
              !RatesService.isPlausible(lastPeso * 1000, for: .ars, previous: lastPeso))
        check("but a steady one ignores the last rate",
              !RatesService.isPlausible(RateSnapshot.builtIn.perEuro(.jpy) * 6, for: .jpy,
                                        previous: RateSnapshot.builtIn.perEuro(.jpy) * 6))

        // A trip with yen on it round-trips through the store.
        do {
            var yen = CheckTrip.snapshot()
            yen.expenses.append(Expense(date: Date(), amount: 1_200, currency: .jpy, payer: .one,
                                        split: .evenly, note: "ramen", country: "Japan"))
            let data = try? JSONEncoder().encode(yen)
            let back = data.flatMap { try? JSONDecoder().decode(TripSnapshot.self, from: $0) }
            check("a stored trip with yen in it reads back",
                  back?.expenses.last?.currency == .jpy)
            check("as the same lowercase code an old build wrote",
                  data.map { String(decoding: $0, as: UTF8.self).contains("\"jpy\"") } == true)
        }

        check("zero is refused", !RatesService.isPlausible(0, for: .thb))
        check("so is a negative rate", !RatesService.isPlausible(-38.35, for: .thb))
        check("and so is a number that isn't one",
              !RatesService.isPlausible(.nan, for: .thb)
              && !RatesService.isPlausible(.infinity, for: .thb))
        // An inverted table — euros-per-unit where units-per-euro was meant —
        // is the shape this catches most usefully, because every figure in it
        // is positive and the old check passed it.
        check("an inverted table is refused",
              !RatesService.isPlausible(1 / RateSnapshot.builtIn.perEuro(.thb), for: .thb))

        print("— money, in euros —")
        print("     spent \(store.homeTextRounded(store.spentHome)) of \(store.homeTextRounded(store.budget))  (\(Int((store.budgetFraction*100).rounded()))%)")
        if let th = store.spent(inCountry: "Thailand") { print("     Thailand \(th.currency.format(th.local))") }
        print("     today \(store.spentTodayText) ≈ \(store.homeTextRounded(store.spentTodayHome))")
        print("     a day is worth \(store.homeTextRounded(store.budgetPerDay))")
        print("     balance: \(store.name(for: store.debtor)) owes \(store.name(for: store.creditor)) \(store.homeText(store.balanceAmountHome))")
        check("Thailand total is ฿62,400", near(store.spent(inCountry: "Thailand")?.local ?? 0, 62_400, 0.5))
        // This used to read `spending.count == expenses.count` at a point where
        // the seeded ledger holds no transfers at all — an assertion of n == n
        // that would have passed just as happily if `spending` had never
        // filtered anything. Put a transfer in and watch it not count.
        do {
            let spendBefore = store.spentHome
            let linesBefore = store.spending.count
            store.add(Expense(date: store.now, amount: 2_000, currency: .thb, payer: .one,
                              split: .evenly, note: "Paid her back", country: "Thailand",
                              kind: .transfer))
            check("spend excludes transfers",
                  store.spending.count == linesBefore && near(store.spentHome, spendBefore, 0.01),
                  "a transfer moved the burn by \(store.spentHome - spendBefore)")
            check("but the ledger still has it",
                  store.expenses.live.count == linesBefore + 1)
            store.expenses.removeAll { $0.note == "Paid her back" }
        }
        check("balance is non-trivial", store.balanceAmountHome > 1)

        print("— the budget is the user's —")
        store.budget = 11_000
        check("day rate follows the budget", near(store.budgetPerDay, 11_000 / 61))
        check("fraction follows the budget", near(store.budgetFraction, store.spentHome / 11_000))
        store.budget = 8_000

        print("— rates drive the totals —")
        // A copy, because the first live rates are written onto its lines for
        // good, and the rest of this store's life is priced at the shipped ones.
        let priced = TripStore(storeKey: nil, snapshot: store.snapshot, ritual: SilentRitualScheduler())
        let before = priced.spentHome
        // A stronger baht means the same bills cost more euros.
        priced.rates.applyForTesting(RateSnapshot(
            perEuro: ["EUR": 1, "USD": 1.138, "GBP": 0.854, "THB": RateSnapshot.builtIn.perEuro(.thb) / 2, "VND": 29_900, "KRW": 1_666],
            updatedAt: Date(), source: .live))
        check("halving the rate doubles the euro total", near(priced.spentHome, before * 2, 0.5),
              "\(Int(before)) -> \(Int(priced.spentHome))")
        check("live disclaimer names an age",
              priced.rates.disclaimer.contains("updated") || priced.rates.disclaimer.contains("cached"),
              "got '\(priced.rates.disclaimer)'")

        print("— moving the dates —")
        let newStart = Calendar.trip.date(byAdding: .day, value: 30, to: store.start)!
        store.setStart(newStart)
        check("today is now before departure", store.phase.isBefore, "phase \(store.phase)")
        check("everything written moved with it",
              store.expenses.allSatisfy { (1...12).contains(store.dayNumber(for: $0.date)) })
        check("stamps moved too", store.stamps.compactMap(\.earnedOn).allSatisfy { store.dayNumber(for: $0) <= 12 })
        store.setStart(CheckTrip.defaultStart())
        check("day 12 again after moving back", store.dayNumber == 12, "got \(store.dayNumber)")
        check("expenses land on days 1–12 again",
              Set(store.spending.map { store.dayNumber(for: $0.date) }) == Set(1...12))

        print("— changing the length —")
        store.setEnd(Calendar.trip.date(byAdding: .day, value: 29, to: store.start)!)
        check("30 days", store.dayCount == 30, "got \(store.dayCount)")
        check("itinerary overruns and says so", store.itineraryOverrun == 31, "got \(store.itineraryOverrun)")
        check("day rate rose", near(store.budgetPerDay, 8_000 / 30))
        store.setDayCount(61)
        check("back to 61", store.dayCount == 61 && store.itineraryOverrun == 0)

        print("— editing the itinerary —")
        let firstStop = store.legs[0].segments[0]
        let originalNights = firstStop.nights
        store.setNights(originalNights + 3, forSegment: firstStop.id)
        check("the stop got longer", store.legs[0].segments[0].nights == originalNights + 3)
        check("days stay contiguous after a resize", isContiguous(store.itinerary))
        check("everything after it shifted",
              store.legs[0].segments[1].startDay == firstStop.startDay + originalNights + 3)
        store.setNights(originalNights, forSegment: firstStop.id)

        let thailand = store.legs[0]
        store.moveSegments(inLeg: thailand.id, from: IndexSet(integer: 3), to: 0)
        check("reordering moves the stop", store.legs[0].segments[0].title == thailand.segments[3].title)
        check("days stay contiguous after a reorder", isContiguous(store.itinerary))
        store.moveSegments(inLeg: thailand.id, from: IndexSet(integer: 0), to: 4)

        let nightsBefore = store.itinerary.totalNights
        store.addSegment(title: "Hue", nights: 4, toLeg: store.legs[1].id)
        check("adding a stop adds its nights", store.itinerary.totalNights == nightsBefore + 4)
        check("days stay contiguous after an add", isContiguous(store.itinerary))
        let added = store.legs[1].segments.first { $0.title == "Hue" }!
        store.removeSegment(added.id)
        check("removing it puts the nights back", store.itinerary.totalNights == nightsBefore)
        check("days stay contiguous after a remove", isContiguous(store.itinerary))

        store.addLeg(country: "Cambodia", currency: .usd, firstStop: "Siem Reap", nights: 5)
        check("a new country lands at the end", store.legs.last?.country == "Cambodia")
        check("its currency joins the trip", store.tripCurrencies.contains(.usd))
        store.removeLeg(store.legs.last!.id)
        check("and comes back out again", store.legs.count == 3 && !store.tripCurrencies.contains(.usd))

        print("— settling, which takes both of them —")
        let spendBefore = store.spentHome
        let owed = store.balanceAmountHome
        let debtor = store.debtor
        store.role = debtor.other                     // the creditor raises it
        let proposal = store.proposeSettlement(note: "Settled in cash", in: .thb)
        check("a proposal exists", proposal != nil)
        check("it records who owes", proposal?.debtor == debtor)
        check("nothing has cleared yet", near(store.balanceAmountHome, owed),
              "balance moved to \(store.balanceAmountHome)")
        check("it's waiting on the other phone", store.pendingSettlement?.awaiting == debtor)
        check("this phone can't confirm its own", !store.settlementNeedsMyConfirmation)

        store.role = debtor                           // the debtor agrees
        check("now it's waiting on this one", store.settlementNeedsMyConfirmation)
        store.confirmSettlement(proposal!.id)
        check("balance clears to zero", near(store.netBalanceHome, 0), "left \(store.netBalanceHome)")
        check("settling doesn't change the burn", near(store.spentHome, spendBefore),
              "\(Int(spendBefore)) -> \(Int(store.spentHome))")
        store.applyConfirmedSettlements()
        check("applying twice is a no-op", near(store.netBalanceHome, 0))
        store.role = .one

        print("— custom split —")
        var custom = Expense(date: store.now, amount: 1000, currency: .thb, payer: .one,
                             split: .custom, note: "test", country: "Thailand", customShare: 0.25)
        check("custom share owed", near(custom.balanceFactor, 0.25))
        custom.split = .mineOnly
        check("mine only owes nothing", custom.balanceFactor == 0)
        custom.split = .evenly
        custom.payer = .two
        check("payer flips the sign", near(custom.balanceFactor, -0.5))

        print("— letters —")
        check("12 letters", store.letters.count == 12)
        check("4 open", store.openLetters.count == 4, "got \(store.openLetters.count)")
        check("visible sealed + hidden == 8", store.sealedLetters.count + store.hiddenLetterCount == 8)
        check("the other traveller doesn't merely not see them — she has none",
              { let phone = store.snapshot
                store.adopt(.two)
                let held = store.letters.count
                let visible = store.lettersVisible
                store.adopt(.one)
                store.letters = phone.letters
                return held == 0 && !visible }())

        print("— stamps —")
        check("11 stamps", store.stamps.count == 11)
        check("4 earned", store.earnedStamps.count == 4, "got \(store.earnedStamps.count)")
        check("Hội An is number 7", store.stamps.first { $0.code == "HOI" }?.index == 7)
        let unlocked = store.arrive(at: store.nextStamp!)
        check("arriving earns the stamp", store.earnedStamps.count == 5)
        check("Chiang Rai unlocks nothing", unlocked.isEmpty, "got \(unlocked.map(\.number))")
        let hanoiLetters = store.arrive(at: store.nextStamp!)
        check("Hanoi opens letter 5", hanoiLetters.map(\.number) == [5], "got \(hanoiLetters.map(\.number))")
        check("that letter is now open", store.letters.first { $0.number == 5 }?.isOpen == true)

        print("— journal —")
        check("slot one has 3 pages", store.entries(for: .one).count == 3)
        check("slot two has 2 pages", store.entries(for: .two).count == 2)
        check("today is unwritten", store.tonightsEntry == nil)
        store.save(entry: JournalEntry(dayNumber: 12, date: store.now, city: "Chiang Mai",
                                       line: "Wrong bus, better temple",
                                       tags: ["soaked"], hasPhoto: true, author: .one))
        check("today is written", store.tonightsEntry != nil)
        check("page count grew", store.nightsWritten == 4, "got \(store.nightsWritten)")

        // `save(entry:)` keys on `(dayNumber, author)` and replaces in place.
        // Only the append branch was covered above, which is the half that
        // can't lose anything: the replace branch is the one that runs every
        // time somebody reopens last night's page from the book, and if it
        // ever appended instead, a page edited three times would print three
        // times.
        store.save(entry: JournalEntry(dayNumber: 12, date: store.now, city: "Chiang Mai",
                                       line: "She got me back twice as hard",
                                       tags: ["soaked"], hasPhoto: false, author: .one))
        check("re-saving the same night replaces it", store.nightsWritten == 4, "got \(store.nightsWritten)")
        check("and leaves exactly one page for that night",
              store.entries(for: .one).filter { $0.dayNumber == 12 }.count == 1)
        check("and the new words are what reads back",
              store.entries(for: .one).first { $0.dayNumber == 12 }?.line
                  == "She got me back twice as hard")

        // The key is the pair, not the day. Both of them writing about the
        // same night is two pages, which is the whole premise of the book.
        store.save(entry: JournalEntry(dayNumber: 12, date: store.now, city: "Chiang Mai",
                                       line: "A grandmother with a hose. No mercy.",
                                       tags: [], hasPhoto: false, author: .two))
        check("the other one writing the same night appends",
              store.entries(for: .two).count == 3, "got \(store.entries(for: .two).count)")
        check("and doesn't touch her pages", store.nightsWritten == 4, "got \(store.nightsWritten)")

        // Taking a page out. There was no way to: clearing the line read "Skip
        // tonight" and left the page in the book. The key is the same pair as
        // `save(entry:)`'s, so the other traveller's page for that night stays.
        do {
            let copy = TripStore(storeKey: nil, snapshot: store.snapshot,
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-delete-entry"))
            let theirsBefore = copy.entries(for: copy.role.other).count
            copy.deleteEntry(day: 12)
            check("removing a page takes this phone's page for that night",
                  !copy.myEntries.contains { $0.dayNumber == 12 } && copy.nightsWritten == 3,
                  "got \(copy.nightsWritten)")
            check("and leaves the other one's page for the same night",
                  copy.entries(for: copy.role.other).count == theirsBefore)
            copy.closeTrip()
            let before = copy.nightsWritten
            copy.deleteEntry(day: copy.myEntries.first?.dayNumber ?? 1)
            check("and a closed trip's pages can't be taken out", copy.nightsWritten == before)
        }

        // Swapping a page's photograph has to take the old file with it, or
        // the directory fills with pictures nothing points at and `prune`
        // never sees them as orphans until the trip closes.
        do {
            let photos = PhotoStore.shared
            let base = Storage.directory("Photos")
            for id in ["swap-old", "swap-new"] {
                try? Data("jpeg".utf8).write(to: base.appendingPathComponent("\(id).jpg"))
                try? Data("jpeg".utf8).write(to: base.appendingPathComponent("\(id)-thumb.jpg"))
            }
            let swap = TripStore(storeKey: nil, snapshot: store.snapshot,
                                 ritual: SilentRitualScheduler())
            let night = JournalEntry(dayNumber: 4, date: swap.date(forDay: 4), city: "Bangkok",
                                     line: "The one with the photograph", tags: [],
                                     hasPhoto: true, photoID: "swap-old", author: swap.role)
            swap.save(entry: night)
            check("a page can carry a photograph", photos.exists("swap-old"))

            var replaced = night
            replaced.photoID = "swap-new"
            swap.save(entry: replaced)
            check("swapping it deletes the one it replaced", !photos.exists("swap-old"))
            check("and keeps the one that replaced it", photos.exists("swap-new"))
            check("and the page still points at the new one",
                  swap.entries(for: swap.role).first { $0.dayNumber == 4 }?.photoID == "swap-new")
            photos.delete("swap-new")
        }

        print("— who everybody is —")
        do {
            check("the packed trip arrived packed", store.origin == .packed)
            check("and named", store.name(for: .one) == "Alex" && store.name(for: .two) == "Sam")
            check("a payer has a name on it", store.label(for: .two) == "Sam")
            check("and 'both' isn't a person", store.label(for: .both) == "Both")

            let settingsStamp = store.settingsUpdatedAt
            store.rename(.one, to: "Kim")
            check("renaming a slot takes", store.name(for: .one) == "Kim")
            check("and leaves the other alone", store.name(for: .two) == "Sam")
            check("and doesn't touch the settings", store.settingsUpdatedAt == settingsStamp)

            store.rename(.one, to: "   ")
            check("a blank rename is refused", store.name(for: .one) == "Kim")
            check("and a name is never empty",
                  !store.name(for: .one).isEmpty && !store.name(for: .two).isEmpty
                      && !store.observerName.isEmpty)

            var unnamed = TripNames.blank
            check("an unnamed slot reads as a slot", unnamed[.two] == "Traveller two")
            unnamed.observer = ""
            check("and so does an unnamed observer", unnamed.observerName == "Home")

            // A snapshot round-trip, and then the same snapshot with the fields
            // stripped out of the JSON — the thing that actually happens when
            // a phone that saved before these existed opens this build.
            let encoded = (try? JSONEncoder().encode(store.snapshot)) ?? Data()
            check("names survive a round-trip",
                  TripSnapshot.decode(encoded)?.names == store.names)
            check("and so does the origin",
                  TripSnapshot.decode(encoded)?.origin == .packed)

            if var json = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] {
                json.removeValue(forKey: "names")
                json.removeValue(forKey: "origin")
                let stripped = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
                let old = TripSnapshot.decode(stripped)
                check("a snapshot written before names still opens", old != nil)
                check("and falls back to an unnamed, unfilled trip",
                      old?.names == .blank && old?.origin == .blank)
            } else {
                check("the snapshot is a JSON object", false)
            }

            let payload = (try? JSONEncoder().encode(store.payload)) ?? Data()
            if var json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
                json.removeValue(forKey: "names")
                let stripped = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
                check("a payload written before names still decodes",
                      (try? JSONDecoder().decode(SyncPayload.self, from: stripped))?.names == .blank)
            } else {
                check("the payload is a JSON object", false)
            }

            // Onboarding renames on every continue and takes the slot only at
            // the very end, so that backing out of a wrong tap is possible at
            // all. That split only holds if renaming is genuinely harmless:
            // `adopt(_:)` is the one call allowed to delete letters.
            let lettersBefore = store.letters.count
            let roleBefore = store.role
            let otherBefore = store.name(for: store.role.other)
            store.rename(store.role.other, to: "Somebody else entirely")
            check("naming the other slot is not becoming them",
                  store.role == roleBefore && store.letters.count == lettersBefore,
                  "role \(store.role), \(store.letters.count) letters")
            store.rename(store.role.other, to: otherBefore)

            store.rename(.one, to: "Alex")
        }

        print("— two phones —")
        // A second store on the same box is the other traveller's phone, holding
        // the *same* trip — so it starts from this one's snapshot rather than
        // from whatever happens to be on disk.
        //
        // It used to be built with no snapshot and pick the saved trip up
        // implicitly, which only worked while writes were synchronous. Once they
        // were coalesced it seeded a fresh sample instead, minting new ids for
        // all eleven stamps; the merge unioned them by id, exactly as designed,
        // and the trip quietly ended up with three of everything. Depending on
        // disk timing to decide what a test is testing is the fragility this
        // whole section was supposed to lose.
        let otherBox = LoopbackSyncTransport(named: "checks")
        otherBox.latency = .zero
        let other = TripStore(storeKey: nil, snapshot: store.snapshot,
                              sync: SyncCoordinator(transport: otherBox),
                              ritual: SilentRitualScheduler(),
                              library: TripLibrary(key: "dithoi.library.checks-other"))
        other.role = .two

        do {
            // Both start from the same shared state.
            await store.syncNow()
            await other.syncNow()

            // Each adds a line while the other isn't looking.
            store.add(Expense(date: store.now, amount: 500, currency: .thb, payer: .one,
                              split: .evenly, note: "one's round", country: "Thailand"))
            other.add(Expense(date: other.now, amount: 300, currency: .thb, payer: .two,
                              split: .evenly, note: "two's round", country: "Thailand"))

            await store.syncNow()
            await other.syncNow()
            await store.syncNow()

            check("neither round was lost",
                  store.expenses.contains { $0.note == "two's round" } &&
                  store.expenses.contains { $0.note == "one's round" })
            check("both phones agree on the ledger",
                  Set(store.expenses.map(\.id)) == Set(other.expenses.map(\.id)),
                  "\(store.expenses.count) vs \(other.expenses.count)")

            // Both set a meeting point offline; the later one wins and is announced.
            store.setMeetingPoint(CheckTrip.meetingPointOptions[1])
            try? await Task.sleep(for: .milliseconds(20))
            other.setMeetingPoint(CheckTrip.meetingPointOptions[2])
            await other.syncNow()
            await store.syncNow()
            check("the later meeting point wins",
                  store.meeting.place == CheckTrip.meetingPointOptions[2].place,
                  "got \(store.meeting.place)")
            check("and the loser is told about it",
                  store.sync.notices.contains { $0.text.contains("meeting point") },
                  "notices: \(store.sync.notices.map(\.text))")
            // Losing the round is not the same as never having been there. The
            // place that lost has to stay somewhere both phones can offer it
            // back, or one of them typed a gate the app then forgot.
            await other.syncNow()
            let lost = CheckTrip.meetingPointOptions[1].place
            check("and the place that lost is still on both phones",
                  store.meetingPlaces.contains { $0.place == lost } &&
                  other.meetingPlaces.contains { $0.place == lost },
                  "here \(store.meetingPlaces.map(\.place)), there \(other.meetingPlaces.map(\.place))")
            check("and the two histories agree",
                  store.meetingPlaces.map(\.place) == other.meetingPlaces.map(\.place),
                  "\(store.meetingPlaces.map(\.place)) vs \(other.meetingPlaces.map(\.place))")

            // Each phone names itself in the same round. Both names have to
            // survive, which is what per-slot stamping buys over merging them
            // in the settings blob.
            store.rename(.one, to: "Kim")
            other.rename(.two, to: "Noor")
            await store.syncNow()
            await other.syncNow()
            await store.syncNow()
            check("both renames survived one round",
                  store.name(for: .one) == "Kim" && store.name(for: .two) == "Noor",
                  "\(store.name(for: .one)) / \(store.name(for: .two))")
            check("and both phones agree",
                  other.name(for: .one) == "Kim" && other.name(for: .two) == "Noor",
                  "\(other.name(for: .one)) / \(other.name(for: .two))")

            // A rename must not be able to win an argument about the dates.
            let datesBefore = store.start
            store.rename(.one, to: "Kimberley")
            try? await Task.sleep(for: .milliseconds(20))
            other.setStart(Calendar.trip.date(byAdding: .day, value: 3, to: other.start) ?? other.start)
            await other.syncNow()
            await store.syncNow()
            check("a rename doesn't move the dates",
                  store.start != datesBefore && store.start == other.start,
                  "\(store.start.shortDate) vs \(other.start.shortDate)")
            check("and the rename still stuck", store.name(for: .one) == "Kimberley")

            // The one at home is a third phone on the same channel, pushing
            // under a traveller's role. It must not be able to claim a slot it
            // has only ever read.
            // Same trip, third phone — so from this trip's snapshot, for the
            // same reason as `other` above.
            let atHome = TripStore(storeKey: nil, snapshot: store.snapshot,
                                   sync: SyncCoordinator(transport: {
                                       let box = LoopbackSyncTransport(named: "checks")
                                       box.latency = .zero; return box
                                   }()),
                                   letterPost: LoopbackLetterDropTransport(named: "checks-observer"),
                                   ritual: SilentRitualScheduler(),
                                   library: TripLibrary(key: "dithoi.library.checks-home"))
            atHome.participant = .writer
            atHome.role = .one
            await atHome.syncNow()
            await store.syncNow()
            check("the observer can't take a traveller's name",
                  store.name(for: .one) == "Kimberley", "got \(store.name(for: .one))")

            // A notice is written with whatever the merge just settled on, not
            // with whatever this phone happened to be holding.
            store.sync.notices.forEach(store.sync.dismiss)
            other.setStart(Calendar.trip.date(byAdding: .day, value: 1, to: other.start) ?? other.start)
            await other.syncNow()
            await store.syncNow()
            check("a notice uses the chosen name",
                  store.sync.notices.contains { $0.text.contains("Noor") },
                  "notices: \(store.sync.notices.map(\.text))")

            store.rename(.one, to: "Alex")
            other.rename(.two, to: "Sam")
            await store.syncNow()
            await other.syncNow()
            await store.syncNow()

            // An itinerary edited on one phone reaches the other.
            other.addSegment(title: "Ninh Binh", nights: 2, toLeg: other.legs[1].id)
            await other.syncNow()
            await store.syncNow()
            check("the itinerary crossed over",
                  store.itinerary.allSegments.contains { $0.title == "Ninh Binh" })

            // The journal never does.
            other.save(entry: JournalEntry(dayNumber: 3, date: other.now, city: "Bangkok",
                                           line: "Private to slot two", tags: [],
                                           hasPhoto: false, author: .two))
            await other.syncNow()
            await store.syncNow()
            check("journals never sync",
                  !store.journal.contains { $0.line == "Private to slot two" })

            // Nor do moments, for the same reason and by the same mechanism —
            // there is no field to carry them.
            other.addMoment(note: "The cat that sat on the map")
            await other.syncNow()
            await store.syncNow()
            check("moments never sync",
                  !store.moments.contains { $0.note == "The cat that sat on the map" },
                  "\(store.moments.count) here, \(other.moments.count) there")

            // Two trips are two trips. A payload from a different one is not a
            // conflict to merge, it's somebody else's book.
            let before = store.expenses.count
            var foreign = other.payload
            foreign.tripID = UUID()
            foreign.expenses.append(Expense(date: other.now, amount: 9_999, currency: .thb,
                                            payer: .one, split: .evenly,
                                            note: "Another trip entirely", country: "Nowhere"))
            let (result, refusalNotices) = SyncMerge.merge(local: store.payload, remote: foreign, as: .one)
            check("a payload from another trip is refused",
                  result.expenses.count == before &&
                  !result.expenses.contains { $0.note == "Another trip entirely" })
            check("and says so rather than silently doing nothing",
                  refusalNotices.contains { $0.text.contains("different trip") })
        }

        print("— a meeting point nobody agreed —")
        do {
            // A blank trip carries a `MeetingPoint` that exists without being an
            // answer: empty place, empty detail, `.distantPast`. Three screens
            // drew it as though somebody had chosen it. Papers printed
            // ". Agreed at 00:53." — a bare full stop where the place goes, and
            // year one put through a time formatter — and Separated, the 2am
            // screen, said "Go to the" over an empty card captioned "show this
            // to a driver". `TodayView` was asking the question correctly and
            // keeping the answer private, which is how the other two never got
            // it.
            let blank = TripStore(storeKey: nil,
                                  sync: SyncCoordinator(transport: {
                                      let box = LoopbackSyncTransport(named: "checks-nopoint")
                                      box.latency = .zero
                                      box.erase()
                                      return box
                                  }()),
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-nopoint"))
            check("a blank trip has agreed nowhere", !blank.meeting.isSet)
            check("and its stamp is not a time of day",
                  blank.meeting.setAt == .distantPast,
                  "\(blank.meeting.setAt)")

            // Whitespace is not a place. `isSet` reads `placeKey`, which trims,
            // so the three screens can't disagree about whether " " counts —
            // and `meetingLine` used to ask `place.isEmpty`, which says it does.
            blank.setMeetingPoint(MeetingPoint(place: "   ", detail: "", localScript: "",
                                               setAt: blank.now))
            check("a place of nothing but spaces is still nowhere", !blank.meeting.isSet)
            check("so Separated sends nobody anywhere",
                  blank.separatedHeadline == "Stay where\nyou are", blank.separatedHeadline)

            blank.setMeetingPoint(MeetingPoint(place: "The bridge", detail: "north end",
                                               localScript: "", setAt: blank.now))
            check("and a real one is set", blank.meeting.isSet)
            check("with a stamp somebody actually made",
                  blank.meeting.setAt > .distantPast)

            // The headline's fallback used to be unreachable: splitting "" gives
            // [""] and never nil, so `?? "meeting point"` could not fire and the
            // screen read "Go to the" over a blank line. Same shape as
            // `DayDetailView.cityName` — a `??` behind a split only fires if the
            // split can produce nothing.
            check("Separated leads with the spot", blank.separatedHeadline == "Go to the\nnorth end",
                  blank.separatedHeadline)
            blank.setMeetingPoint(MeetingPoint(place: "The bridge", detail: "north end, by the steps",
                                               localScript: "", setAt: blank.now))
            check("and only the first part of it", blank.separatedHeadline == "Go to the\nnorth end",
                  blank.separatedHeadline)
            blank.setMeetingPoint(MeetingPoint(place: "The bridge", detail: "  ",
                                               localScript: "", setAt: blank.now))
            check("with no spot it names the place, never a blank line",
                  blank.separatedHeadline == "Go to\nThe bridge", blank.separatedHeadline)

            // "Go to the Second floor": the keyboard capitalises, and the
            // article was put in front of whatever came back.
            for (typed, reads) in [("Second floor", "Go to\nSecond floor"),
                                   ("Đông gate, inside", "Go to\nĐông gate"),
                                   ("the north end", "Go to the\nnorth end"),
                                   ("The north end", "Go to the\nnorth end"),
                                   ("The Second floor", "Go to\nSecond floor"),
                                   ("theatre steps", "Go to the\ntheatre steps"),
                                   ("2nd floor", "Go to the\n2nd floor"),
                                   ("By the ticket windows", "Go to\nThe bridge"),
                                   ("under the clock", "Go to\nThe bridge"),
                                   ("information desk", "Go to the\ninformation desk")] {
                blank.setMeetingPoint(MeetingPoint(place: "The bridge", detail: typed,
                                                   localScript: "", setAt: blank.now))
                check("\"\(typed)\" reads as a sentence on Separated",
                      blank.separatedHeadline == reads, blank.separatedHeadline)
            }
        }

        print("— where they have met before —")
        do {
            // Tonight's meeting point is one value, and setting tomorrow's used
            // to be the end of yesterday's: the picker offered "somewhere
            // you've used" and could name exactly one place, whatever had been
            // typed before it. A gate you walked to and can describe is worth
            // more on day 40 than on day 12.
            let met = TripStore(storeKey: nil, snapshot: store.snapshot,
                                ritual: SilentRitualScheduler(),
                                library: TripLibrary(key: "dithoi.library.checks-met"))
            met.role = .one

            met.setMeetingPoint(MeetingPoint(place: "The bridge", detail: "north end, by the steps",
                                             localScript: "สะพาน", setAt: met.now))
            try? await Task.sleep(for: .milliseconds(20))
            met.setMeetingPoint(MeetingPoint(place: "Bến Thành Market", detail: "the clock tower",
                                             localScript: "", setAt: met.now))

            check("last night's place is still there",
                  met.meetingPlaces.contains { $0.place == "The bridge" },
                  met.meetingPlaces.map(\.place).joined(separator: ", "))
            check("and tonight's is too", met.meetingPlaces.contains { $0.place == "Bến Thành Market" })
            let places = met.meetingPlaces.map(\.place)
            check("most recent first",
                  (places.firstIndex(of: "Bến Thành Market") ?? .max)
                      < (places.firstIndex(of: "The bridge") ?? .max),
                  places.joined(separator: ", "))

            // Same gate, typed again with the detail corrected. One row, not
            // two: the place is the identity, and a list with "The bridge"
            // twice is a list nobody can pick from.
            try? await Task.sleep(for: .milliseconds(20))
            met.setMeetingPoint(MeetingPoint(place: "the BRIDGE  ", detail: "south end now",
                                             localScript: "สะพาน", setAt: met.now))
            check("the same place typed twice is one row",
                  met.meetingPlaces.filter { $0.placeKey == "the bridge" }.count == 1,
                  met.meetingPlaces.map(\.place).joined(separator: ", "))
            check("and it is the newer wording that survives",
                  met.meetingPlaces.first { $0.placeKey == "the bridge" }?.detail == "south end now")
            check("and it is stored as it will be read",
                  met.meetingPlaces.contains { $0.place == "the BRIDGE" },
                  met.meetingPlaces.map(\.place).joined(separator: ", "))

            // The script rides with the place it was written for. It was drawn
            // in green on three screens and typeable on none, so the only ones
            // that ever had one were the four the trip was packed with — in
            // Thai, for twenty-six days in Vietnam and fifteen in Korea.
            check("a place keeps the script it was written with",
                  met.meetingPlaces.first { $0.placeKey == "the bridge" }?.localScript == "สะพาน",
                  met.meetingPlaces.first { $0.placeKey == "the bridge" }?.localScript ?? "nothing")
            check("and a place written without one has none",
                  met.meetingPlaces.first { $0.placeKey == "bến thành market" }?.localScript.isEmpty == true)
            check("so no script sits under another place's name",
                  met.meetingPlaces.allSatisfy { point in
                      point.localScript.isEmpty ||
                      met.meetingPlaces.filter { $0.localScript == point.localScript }.count == 1
                  },
                  met.meetingPlaces.map { "\($0.place)/\($0.localScript)" }.joined(separator: ", "))

            // A place with no name is a row nobody can read, and a trip that
            // has never met anywhere carries exactly that.
            let blank = TripStore(storeKey: nil, snapshot: store.snapshot,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-met-blank"))
            let heldBefore = blank.meetingPlaces.count
            blank.setMeetingPoint(MeetingPoint(place: "  ", detail: "", localScript: "", setAt: blank.now))
            check("a nameless place is never remembered",
                  blank.meetingPlaces.count == heldBefore &&
                  !blank.meetingPlaces.contains { $0.placeKey.isEmpty },
                  "\(blank.meetingPlaces.count) vs \(heldBefore)")

            // The observer's guard is on the whole call, so it can't write the
            // history round the back of it either.
            let home = TripStore(storeKey: nil, snapshot: met.snapshot,
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-met-home"))
            home.participant = .writer
            let known = home.meetingPlaces.count
            home.setMeetingPoint(MeetingPoint(place: "The kitchen", detail: "in Utrecht",
                                              localScript: "", setAt: home.now))
            check("home cannot write the history either",
                  home.meetingPlaces.count == known &&
                  !home.meetingPlaces.contains { $0.place == "The kitchen" },
                  home.meetingPlaces.map(\.place).joined(separator: ", "))

            // Dated, therefore moved by the dates. Every other dated collection
            // is shifted by `setStart`; one that isn't drifts out of the trip.
            let bridgeBefore = met.meetingPlaces.first { $0.placeKey == "the bridge" }?.setAt
            met.setStart(Calendar.trip.date(byAdding: .day, value: 4, to: met.start) ?? met.start)
            let bridgeAfter = met.meetingPlaces.first { $0.placeKey == "the bridge" }?.setAt
            let shifted = Calendar.trip.days(from: bridgeBefore ?? met.now, to: bridgeAfter ?? met.now)
            check("moving the dates moves the history with them", shifted == 4, "\(shifted) days")

            // And it is part of the trip, so it is part of what the trip is.
            let encoded = (try? JSONEncoder().encode(met.snapshot)) ?? Data()
            check("the history survives a round-trip",
                  TripSnapshot.decode(encoded)?.meetingPlaces.map(\.place) == met.meetingPlaces.map(\.place))
            if var json = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] {
                json.removeValue(forKey: "meetingPlaces")
                let stripped = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
                let old = TripSnapshot.decode(stripped)
                check("a trip saved before it existed still opens", old != nil)
                check("and remembers nowhere rather than nothing at all",
                      old?.meetingPlaces.isEmpty == true)
            } else {
                check("the snapshot is a JSON object", false)
            }

            // A phone on the older build says nothing about the history. Saying
            // nothing must not read as "we have met nowhere" — the merge
            // unions, so an erasure here is one phone forgetting for both.
            let wire = (try? JSONEncoder().encode(met.payload)) ?? Data()
            if var json = try? JSONSerialization.jsonObject(with: wire) as? [String: Any] {
                json.removeValue(forKey: "meetingPlaces")
                let stripped = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
                if let old = try? JSONDecoder().decode(SyncPayload.self, from: stripped) {
                    let merged = SyncMerge.merge(local: met.payload, remote: old, as: .one).payload
                    check("an older phone takes no place away",
                          Set(merged.meetingPlaces.map(\.placeKey))
                              .isSuperset(of: met.meetingPlaces.map(\.placeKey)),
                          merged.meetingPlaces.map(\.place).joined(separator: ", "))
                    // And what that phone *did* set still has to be offerable,
                    // since its own copy carried no history to bring it over.
                    var older = old
                    older.meetingPoint = StampedMeetingPoint(
                        value: MeetingPoint(place: "Gate 3", detail: "by the taxis",
                                            localScript: "", setAt: met.now),
                        updatedAt: met.now.addingTimeInterval(60), setBy: .two)
                    let after = SyncMerge.merge(local: met.payload, remote: older, as: .one).payload
                    check("and the point it did set joins the history",
                          after.meetingPlaces.contains { $0.place == "Gate 3" },
                          after.meetingPlaces.map(\.place).joined(separator: ", "))
                } else {
                    check("a payload written before the history still decodes", false)
                }
            } else {
                check("the payload is a JSON object", false)
            }
        }

        print("— where you are standing —")
        do {
            // The screen this feeds is the 2am one. It used to print Thailand's
            // numbers under a label computed from the current leg.
            check("Thailand's numbers are Thailand's",
                  CountryFacts.lookup("Thailand")?.emergencyLine == "191 police · 1669 medical")
            check("and Vietnam's are not",
                  CountryFacts.lookup("Vietnam")?.emergencyLine == "113 police · 115 medical · 114 fire")
            check("and Korea's are neither",
                  CountryFacts.lookup("South Korea")?.emergencyLine == "112 police · 119 medical")

            check("no two countries on this trip share a line",
                  Set(store.legs.compactMap { CountryFacts.lookup($0.country)?.emergencyLine }).count
                      == store.legs.count)

            // The itinerary editor asks for the country with a TextField, so
            // most of what people type will not be in the table.
            check("somewhere the app has never heard of returns nothing",
                  CountryFacts.lookup("Wakanda") == nil)
            check("and so does an empty country",
                  CountryFacts.lookup("") == nil && CountryFacts.lookup("   ") == nil)

            check("the spelling people use resolves",
                  CountryFacts.lookup("Korea") == CountryFacts.lookup("South Korea")
                      && CountryFacts.lookup("Việt Nam") == CountryFacts.lookup("Vietnam")
                      && CountryFacts.lookup("  the netherlands ") == CountryFacts.lookup("Netherlands"))
            // Same number, different country — the line matches, the name on
            // the label doesn't, which is the whole point of keeping `country`.
            check("the EU answers 112 everywhere",
                  ["Portugal", "Netherlands", "Spain", "Greece", "Belgium"].allSatisfy {
                      CountryFacts.lookup($0)?.emergencyLine == "112 for anything"
                  })
            check("but each one still says its own name",
                  CountryFacts.lookup("Holland")?.country == "Netherlands"
                      && CountryFacts.lookup("Portugal")?.country == "Portugal")

            // Every leg of the packed trip must be able to speak for itself, or
            // the screen goes quiet in a country they are actually visiting.
            check("every country the packed trip visits is covered",
                  store.legs.allSatisfy { CountryFacts.lookup($0.country) != nil },
                  store.legs.filter { CountryFacts.lookup($0.country) == nil }.map(\.country).joined(separator: ", "))
            check("and the name on the label is the name in the table",
                  store.legs.allSatisfy { CountryFacts.lookup($0.country)?.country == $0.country })
            check("a number is only ever digits",
                  CountryFacts.lookup("Thailand")?.emergency.allSatisfy {
                      $0.number.allSatisfy(\.isNumber) && !$0.number.isEmpty
                  } == true)
            // The tile dials what it prints or nothing. It used to fall back
            // to 112 for a number that didn't parse.
            let unparsed = CountryFacts.everyCountry.flatMap { facts in
                facts.emergency.filter { CountryFacts.dialURL($0.number) == nil }
                    .map { "\(facts.country) \($0.number)" }
            }
            check("every emergency number in the table makes a phone link",
                  unparsed.isEmpty, unparsed.joined(separator: ", "))
            check("and the link is the number, spaces gone",
                  CountryFacts.dialURL("053 243 677")?.absoluteString == "tel://053243677")
            check("something that isn't a number dials nothing",
                  CountryFacts.dialURL("ask at the desk") == nil && CountryFacts.dialURL("") == nil
                      && CountryFacts.dialURL("  ") == nil)

            // The card's other two columns. Both are optional per country, and
            // both are governed by the same rule the numbers are: say nothing
            // rather than say something that might be wrong.
            let table = CountryFacts.everyCountry

            // The invariant that keeps the phrases honest. A phrase is written
            // in one script, and the country that has no single language has no
            // single script either — so a country claiming phrases while
            // declining to name a language is claiming to know something it has
            // already said it doesn't.
            check("nothing has phrases without a language",
                  table.allSatisfy { $0.phrases == nil || $0.language != nil },
                  table.filter { $0.phrases != nil && $0.language == nil }
                      .map(\.country).joined(separator: ", "))
            check("and the ones with no single language stay quiet",
                  ["Belgium", "India", "Canada", "Switzerland", "South Africa", "Luxembourg"]
                      .allSatisfy { CountryFacts.lookup($0)?.phrases == nil })

            check("a phrase is never blank",
                  table.compactMap(\.phrases).allSatisfy {
                      !$0.doctor.trimmingCharacters(in: .whitespaces).isEmpty
                          && !$0.lostPassport.trimmingCharacters(in: .whitespaces).isEmpty
                  })
            // A phrase that came back as the English is a phrase nobody wrote —
            // the failure mode of a table filled in by copying the column
            // header down.
            check("and never just the English it stands in for",
                  table.compactMap(\.phrases).allSatisfy {
                      $0.doctor != "I need a doctor" && $0.lostPassport != "I've lost my passport"
                  })
            check("and the two are never the same sentence",
                  table.compactMap(\.phrases).allSatisfy { $0.doctor != $0.lostPassport })

            // Two countries can share a language label and not a script. Both
            // say "Mandarin"; one is written in traditional characters and the
            // other in simplified, which is why phrases hang off the country.
            check("a shared language label doesn't mean a shared script",
                  CountryFacts.lookup("Taiwan")?.phrases != CountryFacts.lookup("China")?.phrases)

            check("every country that names sockets names some",
                  table.compactMap(\.power).allSatisfy { !$0.sockets.isEmpty })
            check("and says what comes out of them",
                  table.compactMap(\.power).allSatisfy { $0.mains.contains("V") })
            check("sockets are single letters",
                  table.compactMap(\.power).allSatisfy {
                      $0.sockets.allSatisfy { $0.count == 1 && $0.allSatisfy(\.isLetter) }
                  })
            check("every country the packed trip visits knows its sockets",
                  store.legs.allSatisfy { CountryFacts.lookup($0.country)?.power != nil },
                  store.legs.filter { CountryFacts.lookup($0.country)?.power == nil }
                      .map(\.country).joined(separator: ", "))
            check("Korea runs at 60 Hz and Thailand at 50",
                  CountryFacts.lookup("South Korea")?.power?.mains == "220 V · 60 Hz"
                      && CountryFacts.lookup("Thailand")?.power?.mains == "230 V · 50 Hz")
            check("and the socket line reads as a line",
                  CountryFacts.lookup("South Korea")?.power?.socketLine == "Type C, F")

            // What Papers asks before drawing a row at all. A country the app
            // knows only two phone numbers about has no card worth opening —
            // the numbers are already on the Separated screen.
            check("a card is only offered when there is one",
                  CountryFacts.lookup("Thailand")?.hasCard == true
                      && CountryFacts.lookup("Sri Lanka")?.hasCard == true)
            check("and every leg of the packed trip has one",
                  store.legs.allSatisfy { CountryFacts.lookup($0.country)?.hasCard == true })
        }

        print("— what a transport has to do —")
        do {
            // Both CloudKit transports are written and neither has ever
            // executed, so what pins them is a written-down set of semantics
            // that the implementations which *do* run have to satisfy. Running
            // it here means the two can't quietly come to mean different
            // things — which is exactly what had happened to the old CloudKit
            // transport, where one fixed record name meant "the trip" while
            // every caller meant "this trip".
            let conformanceBox = LoopbackSyncTransport(named: "checks-conformance")
            conformanceBox.latency = .zero
            conformanceBox.erase()
            for result in await TransportConformance.sync(conformanceBox, tripID: UUID()) {
                check(result.label, result.passed, result.detail)
            }
            conformanceBox.erase()

            let conformancePost = LoopbackLetterDropTransport(named: "checks-conformance")
            conformancePost.erase()
            for result in await TransportConformance.letters(conformancePost, tripID: UUID()) {
                check(result.label, result.passed, result.detail)
            }
            conformancePost.erase()

            // The inert pair. They can be built and asked what they are, which
            // is all that is honest to claim about them on a machine with no
            // developer team — the suite above is waiting for the day there is
            // one.
            let cloud = CloudKitSyncTransport()
            check("the real transport says it isn't usable in this build",
                  !cloud.isAvailable && cloud.unavailableReason != nil)
            check("and refuses rather than pretending",
                  await { () -> Bool in
                      do { _ = try await cloud.pull(tripID: UUID()); return false }
                      catch { return true }
                  }())
            // The letter box gets the full switched-off contract rather than a
            // pair of ad-hoc lines, because the shape of its failure is what
            // `postLetters` and home mode both read.
            for result in await TransportConformance.inert(CloudKitLetterDropTransport(),
                                                           tripID: UUID()) {
                check(result.label, result.passed, result.detail)
            }

            // The line C1 was actually missing. `CloudKitLetterDropTransport`
            // has existed and compiled since Phase 2 and was constructed
            // nowhere: `TripStore` built a loopback unconditionally while
            // `SyncCoordinator` probed and picked, so switching iCloud on would
            // have moved the trip and left the letters on a file. Both branches,
            // because only one of them is reachable in this build.
            //
            // The no-iCloud branch used to be the file box, which wrote every
            // sealed letter in clear into the container root, in every backup.
            check("with no iCloud, letters go nowhere and say so",
                  chooseLetterTransport(cloudAvailable: false) is ClosedLetterDropTransport)
            check("and with iCloud they go to iCloud",
                  chooseLetterTransport(cloudAvailable: true) is CloudKitLetterDropTransport)
            check("a store picks the same way, rather than always the file",
                  TripStore(storeKey: nil, ritual: SilentRitualScheduler()).letterPost
                      is ClosedLetterDropTransport)
            for result in await TransportConformance.inert(ClosedLetterDropTransport(),
                                                           tripID: UUID()) {
                check("closed letterbox: " + result.label, result.passed, result.detail)
            }
            check("and the loopback admits it isn't a postal service",
                  LoopbackLetterDropTransport().unavailableReason?.isEmpty == false)

            // The sync line. The default coordinator used to fall back to the
            // loopback, which succeeds, so every screen said "synced just now"
            // about a file on this phone.
            let defaultSync = SyncCoordinator()
            check("with no iCloud, the trip's sync is CloudKit, switched off",
                  defaultSync.transport is CloudKitSyncTransport
                      && !defaultSync.transport.isAvailable)
            check("and the sync line says the trip is on this phone",
                  defaultSync.summary == "on this phone", defaultSync.summary)
            check("with the reason one tap further in",
                  defaultSync.detail?.isEmpty == false)
            check("and its transport isn't named as iCloud",
                  defaultSync.transportName == "Only on this phone")
            let offline = TripStore(storeKey: nil, ritual: SilentRitualScheduler())
            await offline.syncNow()
            check("a round on a build with no iCloud stamps nothing",
                  offline.sync.lastSyncedAt == nil)
            check("and still says on this phone afterwards",
                  offline.sync.summary == "on this phone")

            // A home phone with a closed letterbox: the post is skipped, so
            // the problem is the plain reason, not a refusal dressed as an
            // error.
            let closedHome = TripStore(storeKey: nil, ritual: SilentRitualScheduler())
            closedHome.participant = .writer
            closedHome.writeTo(.one)
            let closedDraft = closedHome.startLetter(title: "Waiting", condition: .nextOnline)
            closedHome.seal(closedDraft.id)
            await closedHome.postLetters()
            check("a closed letterbox isn't recorded as a failed post",
                  closedHome.lastPostFailure == nil && closedHome.lastPostedAt == nil)
            check("but the letters are stuck, and it says why",
                  closedHome.lettersAreStuck
                      && closedHome.letterPostProblem == ClosedLetterDropTransport().unavailableReason)
        }

        print("— no plaintext copies outside the store —")
        do {
            // The boxes earlier builds left in the container root are swept.
            let root = Storage.container
            let strays = ["loopback-shared.json", "letters-one.json", "letters-two.json"]
            for name in strays {
                try? Data("{}".utf8).write(to: root.appendingPathComponent(name))
            }
            let keeper = root.appendingPathComponent("keep-me.json")
            try? Data("{}".utf8).write(to: keeper)
            let swept = Storage.sweepStrayLoopbackFiles()
            check("the sweep removes every stray box in the root",
                  Set(swept) == Set(strays), "\(swept)")
            check("and nothing of them is left",
                  strays.allSatisfy { !FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) })
            check("and it leaves other files alone",
                  FileManager.default.fileExists(atPath: keeper.path))
            try? FileManager.default.removeItem(at: keeper)

            // The boxes the checks still use live in their own folder, out of
            // backups, never in the root.
            let box = LoopbackSyncTransport(named: "checks-where")
            box.latency = .zero
            try? await box.push(SyncPayload.empty(tripID: UUID()))
            let rootNames = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            check("a loopback box is not written to the container root",
                  !rootNames.contains("loopback-checks-where.json"))
            check("it is in the loopback folder",
                  FileManager.default.fileExists(atPath: Storage.loopbackDirectory
                      .appendingPathComponent("loopback-checks-where.json").path))
            let excluded = (try? Storage.loopbackDirectory
                .resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup
            check("and that folder is out of backups", excluded == true)
            box.erase()
        }

        print("— a moved start reaches the other phone —")
        do {
            // Two phones on one box. The phone that moves the start shifted its
            // records without re-stamping them, and the other took the new
            // start but kept its unshifted copies on the tie, so the ledgers
            // ended up N days apart for good.
            let box = LoopbackSyncTransport(named: "checks-shift")
            box.latency = .zero
            box.erase()
            let a = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                              sync: SyncCoordinator(transport: box),
                              ritual: SilentRitualScheduler())
            let otherBox = LoopbackSyncTransport(named: "checks-shift")
            otherBox.latency = .zero
            let b = TripStore(storeKey: nil, snapshot: a.snapshot,
                              sync: SyncCoordinator(transport: otherBox),
                              ritual: SilentRitualScheduler())
            b.role = .two

            let edited = Expense(date: a.start, amount: 100, currency: .thb, payer: .one,
                                 split: .evenly, note: "to be edited", country: "Thailand")
            let deleted = Expense(date: a.start, amount: 200, currency: .thb, payer: .one,
                                  split: .evenly, note: "to be deleted", country: "Thailand")
            a.add(edited)
            a.add(deleted)
            a.addMoment(note: "a moment on A only")
            let momentBefore = a.moments.last?.capturedAt
            let editedDay = a.dayNumber(for: edited.date)
            await a.syncNow()
            await b.syncNow()
            await a.syncNow()

            try? await Task.sleep(for: .milliseconds(20))
            b.setStart(Calendar.trip.date(byAdding: .day, value: 3, to: b.start) ?? b.start)
            // A edits and deletes after B's move, before it has heard of it.
            try? await Task.sleep(for: .milliseconds(20))
            if var line = a.expenses.first(where: { $0.id == edited.id }) {
                line.amount = 150
                a.update(line)
            }
            a.delete(deleted.id)

            await b.syncNow()
            await a.syncNow()
            await b.syncNow()

            func line(_ store: TripStore, _ id: UUID) -> Expense? {
                store.expenses.first { $0.id == id }
            }
            check("both phones take the new start", a.start == b.start)
            let shared = Set(a.expenses.map(\.id)).union(b.expenses.map(\.id))
            let disagreeing = shared.filter { line(a, $0)?.date != line(b, $0)?.date }
            check("and every expense sits on the same date on both",
                  disagreeing.isEmpty, "\(disagreeing.count) apart")
            check("on the same trip day it was on before the move",
                  line(a, edited.id).map { a.dayNumber(for: $0.date) } == editedDay
                      && line(b, edited.id).map { b.dayNumber(for: $0.date) } == editedDay)
            check("an edit made before hearing of the move survives it",
                  line(a, edited.id)?.amount == 150 && line(b, edited.id)?.amount == 150)
            check("and a delete stays deleted",
                  line(a, deleted.id)?.isDeleted == true && line(b, deleted.id)?.isDeleted == true)
            let stampsApart = a.stamps.filter { stamp in
                b.stamps.first { $0.id == stamp.id }?.earnedOn != stamp.earnedOn
            }
            check("the stamps agree too", stampsApart.isEmpty, "\(stampsApart.count) apart")
            check("and a moment that never travels moved with its phone",
                  a.moments.last.map { m in momentBefore.map { Calendar.trip.days(from: $0, to: m.capturedAt) == 3 } ?? false } == true)

            // And back the other way, from the other phone.
            try? await Task.sleep(for: .milliseconds(20))
            a.setStart(Calendar.trip.date(byAdding: .day, value: -2, to: a.start) ?? a.start)
            await a.syncNow()
            await b.syncNow()
            await a.syncNow()
            check("a move back is carried the same way",
                  a.start == b.start
                      && line(a, edited.id)?.date == line(b, edited.id)?.date
                      && line(b, edited.id).map { b.dayNumber(for: $0.date) } == editedDay)
            box.erase()
        }

        print("— a composer's photograph survives the prune —")
        do {
            let held = UUID().uuidString
            let loose = UUID().uuidString
            let folder = Storage.directory("Photos")
            for id in [held, loose] {
                try? Data([0xFF]).write(to: folder.appendingPathComponent("\(id).jpg"))
            }
            PhotoStore.shared.hold(held)
            PhotoStore.shared.prune(keeping: [])
            check("a photo an open composer holds is not pruned",
                  PhotoStore.shared.storedIDs.contains(held))
            check("one nothing holds is",
                  !PhotoStore.shared.storedIDs.contains(loose))
            PhotoStore.shared.release([held])
            PhotoStore.shared.prune(keeping: [])
            check("and once released, it goes like any other",
                  !PhotoStore.shared.storedIDs.contains(held))
        }

        print("— a letter left unwritten leaves nothing —")
        do {
            let home = TripStore(storeKey: nil, ritual: SilentRitualScheduler())
            home.participant = .writer
            home.writeTo(.one)
            let blank = home.startLetter(title: "", condition: .nextOnline)
            check("an empty draft goes when the composer closes",
                  home.discardDraftIfEmpty(blank.id) && !home.letters.contains { $0.id == blank.id })
            let started = home.startLetter(title: "", condition: .nextOnline)
            home.updateDraft(started.id, paragraphs: ["Dear you,"])
            check("one with words in it stays",
                  !home.discardDraftIfEmpty(started.id) && home.letters.contains { $0.id == started.id })
            home.seal(started.id)
            check("and a sealed letter is never a draft to discard",
                  !home.discardDraftIfEmpty(started.id))
        }

        print("— two phones find the same trip —")
        do {
            // The bug this whole flow exists to remove, written down as the
            // thing that must not be true again: every phone mints its own
            // `tripID` on first launch, so two people who each walked
            // onboarding had two trips, and the failure was *silent* — the
            // second phone's pull found no record, which is indistinguishable
            // from being first, so it pushed its own blank trip and reported
            // success. Two phones, both saying synced, neither carrying a word
            // the other wrote.
            let mine = TripStore(storeKey: nil, ritual: SilentRitualScheduler())
            let theirs = TripStore(storeKey: nil, ritual: SilentRitualScheduler())
            check("two phones start on different trips",
                  mine.tripID != theirs.tripID,
                  "which is why an invitation has to move the id")

            // The record name is the only thing an invitation carries that
            // identifies the trip, so the mapping has to survive the round
            // trip. Adopting the wrong id is not a visible failure; it is the
            // silent one above, arrived at from the other end.
            let zone = CKRecordZone.ID(zoneName: CloudKitZone.zoneName,
                                       ownerName: CKCurrentUserDefaultName)
            let name = CloudKitZone.tripRecordID(theirs.tripID, in: zone).recordName
            check("a trip's record name reads back as that trip",
                  CloudKitZone.tripID(fromRecordName: name) == theirs.tripID)
            check("and a record that isn't a trip's answers nothing",
                  CloudKitZone.tripID(fromRecordName: "LetterDrop-\(UUID().uuidString)") == nil,
                  "letters live in the same zone, so the prefix is checked and not trimmed")
            check("and neither does a name with no id behind it",
                  CloudKitZone.tripID(fromRecordName: "Trip-not-a-uuid") == nil)

            // The join itself. Everything else in this section is about
            // learning the id; this is the one call that takes it on.
            let joined = theirs.tripID
            mine.joinTrip(joined, as: .two)
            check("joining takes on the other phone's trip", mine.tripID == joined,
                  "the id is the whole point — `SyncMerge` refuses a mismatch")
            check("and the slot the invitation named", mine.role == .two)
            check("and the trip is open rather than back at onboarding",
                  mine.hasOpened && mine.origin == .packed,
                  "it arrives packed, from the other phone")

            // A trip that was already here is shelved, not overwritten.
            // Joining somebody must not be a way to lose your own two months.
            let held = TripStore(storeKey: nil, ritual: SilentRitualScheduler())
            held.hasOpened = true
            held.tripName = "The one already here"
            held.letters = Array(CheckTrip.letters(start: held.start).prefix(1))
            let shelfBefore = held.library.shelf.count
            let cost = held.joiningDiscards(becoming: .two)
            check("joining in the same slot costs no letters",
                  held.joiningDiscards(becoming: .one).letters == 0)
            held.joinTrip(joined, as: .two)
            check("an open trip goes to the shelf rather than being lost",
                  held.library.shelf.count == shelfBefore + 1,
                  "\(shelfBefore) → \(held.library.shelf.count)")
            check("and what it cost was counted before it was spent",
                  cost.shelvesTrip && cost.letters == 1 && held.letters.isEmpty,
                  "said \(cost.letters) of 1, \(held.letters.count) left")

            // Following the same link twice is ordinary — it is a message in
            // somebody's chat app — and must not shelve the trip and start over.
            let again = mine.library.shelf.count
            mine.offerInvitation(CloudKitSyncTransport.Invitation(
                tripID: joined, slot: .two, title: "Somewhere warm"))
            check("an invitation to the trip already here asks nothing",
                  mine.pendingInvitation == nil && mine.library.shelf.count == again)
            mine.offerInvitation(CloudKitSyncTransport.Invitation(
                tripID: UUID(), slot: .one, title: "A different trip"))
            check("but one to a different trip does", mine.pendingInvitation != nil)
            mine.declineInvitation()
            check("and declining leaves the trip alone",
                  mine.pendingInvitation == nil && mine.tripID == joined)

            // An invitation is a write, so the transport with nobody to invite
            // has to refuse it in the shape everything else refuses in —
            // `TransportConformance.inert`'s rule, one call over.
            let box = LoopbackSyncTransport(named: "checks-invitation")
            check("a transport with nobody to invite refuses",
                  await { () -> Bool in
                      do {
                          _ = try await box.invitation(to: UUID(), named: "Trip", inviting: .two)
                          return false
                      } catch let error as SyncError {
                          return error.isFatal
                      } catch { return false }
                  }(),
                  "a link that opens nothing is the 'Send to —' button again")
        }

        print("— a letter that doesn't get out —")
        do {
            // `postLetters` used to be `try?`. A sealed letter that never left
            // the phone was indistinguishable from a delivered one — same
            // haptic, same animation, same "N delivered" on the home screen.
            final class RefusingPost: LetterDropTransport {
                let name = "Refuses"
                var isAvailable: Bool { true }
                var unavailableReason: String? { nil }
                var posts = 0
                func post(_ drop: LetterDrop, to recipient: Traveller,
                          sealingTo key: Data?) async throws {
                    posts += 1
                    throw SyncError.transport("the wind took it")
                }
                func collect(tripID: UUID, for recipient: Traveller,
                             opening key: Curve25519.KeyAgreement.PrivateKey?) async throws -> LetterDrop? {
                    throw SyncError.transport("the wind took it")
                }
            }

            let refusing = RefusingPost()
            // `.blank`, so the one sealed letter counted below is the one
            // written here rather than twelve out of `SampleTrip`.
            let home = TripStore(storeKey: nil, letterPost: refusing,
                                 ritual: SilentRitualScheduler())
            home.participant = .writer
            home.writeTo(.one)
            let draft = home.startLetter(title: "Nothing gets out", condition: .nextOnline)
            home.updateDraft(draft.id, paragraphs: ["Sealed, and going nowhere."])
            home.seal(draft.id)

            check("nothing has been posted yet", home.lastPostedAt == nil)
            await home.postLetters()
            check("a post that fails is recorded", home.lastPostFailure != nil,
                  "the failure was swallowed")
            check("and does not count as having been sent", home.lastPostedAt == nil)
            check("so the writing side knows the letters are stuck", home.lettersAreStuck)
            check("and has a sentence to show for it",
                  home.letterPostProblem?.isEmpty == false)
            check("the letter itself is untouched — sealed, and still to go",
                  home.sealedByWriter.count == 1)

            // Every foreground re-posts, which is the retry. What was missing
            // was anybody knowing in between.
            let working = LoopbackLetterDropTransport(named: "checks-poststate")
            working.erase()
            let recovered = TripStore(storeKey: nil, snapshot: home.snapshot,
                                      letterPost: working, ritual: SilentRitualScheduler())
            recovered.participant = .writer
            await recovered.postLetters()
            check("a post that works clears the failure", recovered.lastPostFailure == nil)
            check("and stamps when it went", recovered.lastPostedAt != nil)
            // And still stuck, which is the whole of C1 in one assertion: the
            // write succeeded, and it succeeded into a file on this phone. A
            // loopback that reported itself a working postal service is exactly
            // how home mode came to promise deliveries it has never made.
            check("but a file on this phone is still not a postal service",
                  recovered.lettersAreStuck)
            check("and it says which of the two it is",
                  recovered.letterPostProblem == working.unavailableReason)
            working.erase()

            // The asymmetry, on purpose. Telling her a fetch failed tells her a
            // box exists, which is the one thing the addressing withholds.
            let her = TripStore(storeKey: nil, letterPost: refusing,
                                ritual: SilentRitualScheduler())
            her.adopt(.one)
            let arrived = await her.collectLetters()
            check("a failed collection is silent", arrived.isEmpty)
            check("and records nothing she could read as a letter box",
                  her.lastPostFailure == nil && her.lastPostedAt == nil)
        }

        print("— the evening ritual —")
        do {
            var clock = RitualClock()
            check("with nothing learned it falls back to 21:30",
                  clock.learnedMinute == RitualClock.fallbackMinute)
            check("and doesn't jitter until it has a habit",
                  clock.minute(forDay: 3) == RitualClock.fallbackMinute)

            // Three nights around 22:40, one stray 03:10 airport entry.
            func at(_ hour: Int, _ minute: Int) -> Date {
                Calendar.trip.date(bySettingHour: hour, minute: minute, second: 0, of: Date())!
            }
            clock.observe(at(22, 30))
            clock.observe(at(22, 50))
            clock.observe(at(22, 40))
            clock.observe(at(3, 10))
            check("the median ignores the 3am outlier",
                  clock.learnedMinute >= 22 * 60 && clock.learnedMinute <= 23 * 60,
                  "got \(clock.learnedMinute / 60):\(String(format: "%02d", clock.learnedMinute % 60))")
            check("it has learned something", clock.hasLearned)
            check("never at the same minute twice",
                  clock.minute(forDay: 34) != clock.minute(forDay: 35))
            check("but the same day always agrees with itself",
                  clock.minute(forDay: 34) == clock.minute(forDay: 34))
            check("and never before 17:00 or after 23:45",
                  (1...61).allSatisfy { clock.minute(forDay: $0) >= 17 * 60 && clock.minute(forDay: $0) <= 23 * 60 + 45 })

            // A fortnight is the window; older nights fall out of it.
            for _ in 0..<20 { clock.observe(at(19, 0)) }
            check("only the last fortnight counts",
                  clock.learnedMinute == 19 * 60, "got \(clock.learnedMinute)")

            // Crossing a border must not move the habit. Observations are
            // wall-clock minutes, so before this they were counted in whatever
            // zone the phone happened to be in — fly Amsterdam → Bangkok and a
            // learned 22:40 becomes 04:40, night after night, until the prompt
            // has quietly relocated to breakfast.
            let amsterdam = TimeZone(identifier: "Europe/Amsterdam")!
            let bangkok = TimeZone(identifier: "Asia/Bangkok")!
            var home = Calendar.trip
            home.timeZone = amsterdam

            var travelling = RitualClock()
            let nights = (0..<5).map { offset in
                home.date(from: DateComponents(year: 2027, month: 4, day: 3 + offset,
                                               hour: 22, minute: 40))!
            }
            for night in nights.prefix(3) { travelling.observe(night, in: amsterdam) }
            let learnedAtHome = travelling.learnedMinute
            check("the habit is half ten at night", learnedAtHome == 22 * 60 + 40,
                  "got \(learnedAtHome / 60):\(String(format: "%02d", learnedAtHome % 60))")

            // The same instants, now read on a phone that has flown.
            for night in nights.suffix(2) { travelling.observe(night, in: bangkok) }
            check("and it stays there after the flight",
                  travelling.learnedMinute == learnedAtHome,
                  "moved to \(travelling.learnedMinute / 60):\(String(format: "%02d", travelling.learnedMinute % 60))")
            check("because the clock remembers which zone it learned in",
                  travelling.zoneID == amsterdam.identifier)

            // A clock saved before zones existed keeps working.
            let legacy = RitualClock(observations: [22 * 60])
            check("a clock with no zone still answers", legacy.learnedMinute == 22 * 60)

            var offers = BackfillOffers()
            check("yesterday with no page is offered",
                  offers.candidate(today: 36, writtenDays: [34]) == 35)
            check("a written night is not",
                  offers.candidate(today: 36, writtenDays: [34, 35]) == nil)
            check("an older missed night is left alone",
                  offers.candidate(today: 36, writtenDays: [35]) == nil)
            offers.markOffered(35)
            check("asked once, never again",
                  offers.candidate(today: 36, writtenDays: [34]) == nil)

            // The store observes the clock only from tonight's page.
            let solo = TripStore(sync: SyncCoordinator(transport: LoopbackSyncTransport(named: "ritual")),
                                 ritual: SilentRitualScheduler())
            let learnedBefore = solo.ritualClock.observations.count
            solo.save(entry: JournalEntry(dayNumber: solo.dayNumber, date: solo.now,
                                          city: "Chiang Mai", line: "Tonight", tags: [],
                                          hasPhoto: false, author: solo.role))
            check("tonight's page teaches the clock",
                  solo.ritualClock.observations.count == learnedBefore + 1)
            solo.save(entry: JournalEntry(dayNumber: 3, date: solo.date(forDay: 3),
                                          city: "Bangkok", line: "Backfilled", tags: [],
                                          hasPhoto: false, author: solo.role))
            check("backfilling day 3 at lunchtime does not",
                  solo.ritualClock.observations.count == learnedBefore + 1)
        }

        print("— the book —")
        do {
            let plan = store.bookPlan
            check("every written day is a spread",
                  plan.dayCountInBook == store.myEntries.count,
                  "\(plan.dayCountInBook) of \(store.myEntries.count)")
            // The insides of the covers are half of the first spread and half
            // of the last, and neither prints.
            check("page count is two per spread, less the insides of the covers",
                  plan.pageCount == plan.spreads.count * 2 - 2, "\(plan.pageCount) pages")
            check("it opens on the half-title, then the title spread, then the contents",
                  Array(plan.spreads.prefix(3)) == [.opening, .title, .contents(page: 0)])
            check("and the contents start on page 4, after the route",
                  plan.firstPage(ofSpread: BookSpread.contents(page: 0).id) == 4)
            let printedRows = BookPlan.contentsRows(plan.sections)
            check("the printed contents list every section past the front matter",
                  printedRows.count == plan.sections.count - 2
                      && printedRows.allSatisfy { $0.firstPage > 5 },
                  "\(printedRows.map(\.title))")
            check("and its first country row is on the page that opens it",
                  printedRows.first { $0.title != "Before we left" }.map { row in
                      guard case .countryOpener(_, let country, _, _, _, _, _, _, _) = plan.spreads[row.firstPage / 2] else { return false }
                      return row.title.hasPrefix(country)
                  } ?? false, "\(printedRows.first?.title ?? "—")")

            // Contents longer than a page turn onto the facing one, and longer
            // than a spread take another; no row is printed twice or dropped.
            for rows in [0, 1, 10, 11, 15, 20, 21, 29, 41] {
                let sections = (0..<rows).map { BookSection(title: "Row \($0)", firstPage: 10 + $0 * 2, lastPage: 11 + $0 * 2) }
                let spreads = BookPlan.contentsSpreadCount(rows: rows)
                let printed = (0..<spreads).flatMap { page in
                    (0..<2).flatMap { half in BookPlan.contentsRows(sections, page: page, half: half).map(\.title) }
                }
                check("\(rows) contents rows print once each, on \(spreads) spread\(spreads == 1 ? "" : "s")",
                      printed == sections.map(\.title)
                          && spreads == max(1, Int((Double(rows) / Double(BookPlan.contentsRowsPerPage * 2)).rounded(.up))),
                      "\(printed.count) of \(rows)")
            }

            // A trip of many short legs: two contents spreads, and the
            // numbers still point at the countries.
            let shortLegs = (0..<24).map { index in
                Leg(country: "Country \(index)", currency: .eur,
                    segments: [Segment(title: "Stop \(index)", startDay: 1 + index * 2, endDay: 3 + index * 2)])
            }
            let shortEntries = shortLegs.map { leg in
                JournalEntry(dayNumber: leg.startDay, date: store.now, city: leg.country,
                             line: "A night", tags: [], hasPhoto: false, author: store.role)
            }
            let tall = BookPlan.build(entries: shortEntries, legs: shortLegs, stamps: [])
            check("twenty-five rows take two contents spreads",
                  tall.contentsSpreadCount == 2, "\(tall.contentsSpreadCount)")
            check("and every country's row names the page its opener is on",
                  BookPlan.contentsRows(tall.sections).filter { $0.title.hasPrefix("Country") }.allSatisfy { row in
                      guard case .countryOpener(_, let country, _, _, _, _, _, _, _) = tall.spreads[row.firstPage / 2] else { return false }
                      return row.title.hasPrefix(country + " ·")
                  })

            // Nights with no page. The book used to close over them silently;
            // the page after a gap now says which days it skipped.
            let written = Set(store.myEntries.map(\.dayNumber))
            let lastWritten = written.max() ?? 0
            let expectedSkipped = lastWritten > 0 ? (1...lastWritten).filter { !written.contains($0) }.count : 0
            check("the missed nights add up to the days without a page",
                  plan.skippedDays == expectedSkipped, "\(plan.skippedDays) vs \(expectedSkipped)")
            check("and each gap ends the night before a written page",
                  plan.missedBefore.allSatisfy { id, days in
                      store.myEntries.first { $0.id == id }?.dayNumber == days.upperBound + 1
                  })
            check("and none is after the last page",
                  plan.missedBefore.values.allSatisfy { $0.upperBound < lastWritten })
            check("one missed night is a day, two are a range",
                  BookPlan.missedLine(13...13) == "Day 13 · no page"
                      && BookPlan.missedLine(13...14) == "Days 13–14 · no page")
            let gappy = [3, 4, 8].map { day in
                JournalEntry(dayNumber: day, date: store.now, city: "", line: "x", tags: [],
                             hasPhoto: false, author: store.role)
            }
            let gaps = BookPlan.build(entries: gappy, legs: store.legs, stamps: [])
            check("a gap before the first page counts from day 1, and between pages from the last",
                  gaps.missedBefore[gappy[0].id] == 1...2 && gaps.missedBefore[gappy[1].id] == nil
                      && gaps.missedBefore[gappy[2].id] == 5...7 && gaps.skippedDays == 5,
                  "\(gaps.missedBefore.values.map { "\($0)" })")
            check("and closes on the colophon", plan.spreads.last == .closing)
            check("page 1 is the half-title, a right-hand page on its own",
                  plan.firstPage(ofSpread: BookSpread.opening.id) == 1)

            // The bug this replaces: spreads numbered (1, 2), (3, 4), so a
            // day's photograph printed on a right-hand page and its line on the
            // back of the same leaf. Facing pages are an even page and the odd
            // one after it.
            let dayPages = plan.spreads.compactMap { spread -> Int? in
                guard case .day = spread else { return nil }
                return plan.firstPage(ofSpread: spread.id)
            }
            check("every day's photograph faces its line",
                  !dayPages.isEmpty && dayPages.allSatisfy { $0.isMultiple(of: 2) },
                  "\(dayPages.prefix(6))")

            // The last page with content on it is the one before the notes
            // pages and the colophon.
            let lastContent = BookPlan.leftPage(ofSpreadAt: plan.spreads.count - 1 - plan.notesSpreadCount) - 1
            check("contents cover every page up to the notes",
                  plan.sections.last?.lastPage == lastContent,
                  "ends at \(plan.sections.last?.lastPage ?? -1), content to \(lastContent)")
            check("sections never overlap",
                  zip(plan.sections, plan.sections.dropFirst()).allSatisfy { $0.lastPage < $1.firstPage })
            check("no page is written twice",
                  Set(plan.spreads.map(\.id)).count == plan.spreads.count)
            check("the book reaches the fewest pages a printer binds, in an even count",
                  plan.pageCount >= plan.spec.minimumPages && plan.pageCount.isMultiple(of: 2),
                  "\(plan.pageCount)")

            // The night before the flight home. `endDay` is the day they
            // leave, so that day is inside no leg, and the book used to send
            // its page to the back, after every country, under "Elsewhere".
            if let lastLeg = store.legs.last {
                let lastNight = JournalEntry(dayNumber: lastLeg.endDay, date: store.now,
                                             city: "Home soon", line: "Packing", tags: [],
                                             hasPhoto: false, author: store.role)
                let withLast = BookPlan.build(entries: store.myEntries + [lastNight],
                                              legs: store.legs, stamps: store.stamps)
                let page = withLast.firstPage(ofSpread: BookSpread.day(entryID: lastNight.id).id) ?? -1
                let home = withLast.sections.first { $0.firstPage <= page && page <= $0.lastPage }
                check("the last night of the trip is in the last country",
                      home?.title.hasPrefix(lastLeg.country) == true
                          && !withLast.sections.contains { $0.title.hasPrefix("Elsewhere") },
                      "\(home?.title ?? "nowhere")")
            }

            // Thailand → Laos → Thailand. The opener's ordinal was the leg's
            // position found by name with `firstIndex`, so the way back said
            // "First country" — and "3 countries" on the title page.
            if store.legs.count >= 3 {
                var legs = Array(store.legs.prefix(3))
                legs[2].country = legs[0].country
                let entries = legs.map { leg in
                    JournalEntry(dayNumber: leg.startDay, date: store.now, city: leg.country,
                                 line: "A night", tags: [], hasPhoto: false, author: store.role)
                }
                let twice = BookPlan.build(entries: entries, legs: legs, stamps: [])
                let labels = twice.spreads.compactMap { spread -> String? in
                    guard case .countryOpener(_, _, _, _, _, _, let ordinal, let visit, _) = spread else { return nil }
                    return BookPlan.openerLabel(ordinal: ordinal, visit: visit)
                }
                check("a country entered twice is welcomed back, not counted again",
                      labels == ["First country", "Second country", "Back again"], "\(labels)")
            }
            check("the title line counts countries, not legs, and spells both",
                  BookPlan.subtitle(days: 61, countries: 3) == "Sixty-one days, three countries"
                      && BookPlan.subtitle(days: 1, countries: 1) == "One day, one country",
                  BookPlan.subtitle(days: 61, countries: 3))
            check("and drops a clause with nothing in it",
                  BookPlan.subtitle(days: 14, countries: 0) == "Fourteen days")
            check("a section counts nights, and agrees with its number",
                  plan.sections.allSatisfy { !$0.title.contains(" days") && !$0.title.contains("1 nights") },
                  "\(plan.sections.map(\.title))")
            check("past the tenth country the ordinal is a number",
                  BookPlan.openerLabel(ordinal: 11, visit: 1) == "Country 11")

            // A page written somewhere the itinerary no longer covers still
            // belongs in the book. Losing one would be the worst bug this has.
            let orphaned = JournalEntry(dayNumber: store.dayCount + 40, date: store.now,
                                        city: "Nowhere", line: "Off the map", tags: [],
                                        hasPhoto: false, author: store.role)
            let withOrphan = BookPlan.build(entries: store.myEntries + [orphaned],
                                            legs: store.legs, stamps: store.stamps)
            check("a page off the itinerary is still in the book",
                  withOrphan.dayCountInBook == store.myEntries.count + 1)

            // Print maths: 8.5in + 0.125in bleed either side at 300 dpi.
            let spec = BookSpec()
            check("a full-bleed page wants 2,625 px", spec.fullBleedPixels == 2_625,
                  "got \(spec.fullBleedPixels)")
            check("and the trim is one a printer stocks", spec.trimLabel == "8.5 × 8.5 in · square",
                  spec.trimLabel)
            // Squares saved at 8 × 8 are 2,475 px, 283 dpi on this page. That
            // prints as well as 300, and a warning about every photograph
            // already on the phone would be the warning that carries nothing.
            check("a photo cropped for the old trim does not warn",
                  !spec.isSoft(square: 2_475), "\(spec.printedDPI(forSquare: 2_475)) dpi")

            // The check that matters is not the arithmetic, it is that the two
            // subsystems agree. This used to measure 2,600 px and 1,560 px —
            // neither of which the app could produce — while `PhotoStore` saved
            // at 2,048, so every real photo printed soft and every assertion
            // here passed. Measure what the store actually writes.
            let asSaved = PhotoMeasurement(id: UUID(), dayNumber: 34,
                                           pixels: PhotoStore.printLongEdge)
            check("a photo saved by this app prints sharp", !asSaved.isSoft(on: spec),
                  "\(asSaved.dpi(on: spec)) dpi at \(PhotoStore.printLongEdge) px")
            check("and the store keeps them at the book's own size",
                  PhotoStore.printLongEdge == spec.fullBleedPixels)

            let sharp = asSaved
            // A screenshot, or something that arrived over a messaging app.
            let soft = PhotoMeasurement(id: UUID(), dayNumber: 22, pixels: 1_560)
            check("a screenshot at 1,560 px still doesn't", soft.isSoft(on: spec),
                  "\(soft.dpi(on: spec)) dpi")
            check("and the thumbnail is nowhere near print size",
                  PhotoMeasurement(id: UUID(), dayNumber: 1,
                                   pixels: PhotoStore.thumbnailLongEdge).isSoft(on: spec))
            let readiness = PrintReadiness.measure(plan: plan, photos: [sharp, soft],
                                                  entriesWithoutPhoto: 1)
            check("and the print screen names the day", readiness.softPhotos == [22])
            check("a clean book says nothing",
                  PrintReadiness.measure(plan: plan, photos: [sharp], entriesWithoutPhoto: 0).isClean)

            // The printed page has to be square. `BookPDF` draws each half of a
            // spread scaled by `bleedScale` on both axes; it used to use a
            // different ratio for each, so every page came out 1.5% taller than
            // wide — invisible on screen, permanent in a bound book.
            let media = spec.mediaPoints
            let drawnWidth = spec.trimPoints * 2 * spec.bleedScale
            let drawnHeight = spec.trimPoints * spec.bleedScale
            check("bleed scales both axes by the same amount",
                  near(drawnWidth / 2, drawnHeight, 0.0001),
                  "\(drawnWidth / 2) wide vs \(drawnHeight) tall per page")
            check("and a page covers its media box exactly",
                  near(drawnHeight, media, 0.0001), "\(drawnHeight) into \(media)")
            check("so the artwork overflows the trim on every edge",
                  spec.bleedScale > 1 &&
                  near((spec.trimPoints * spec.bleedScale - spec.trimPoints) / 2,
                       spec.bleedPoints, 0.0001))

            let long = BookPlan.build(entries: store.myEntries, legs: store.legs,
                                      stamps: store.stamps, volumes: 2)
            check("two volumes split the days",
                  long.pagesPerVolume.count == 2 && long.pagesPerVolume.allSatisfy { $0 > 0 },
                  "\(long.pagesPerVolume)")

            // The stamps used to be one fixed grid, and everything past about
            // the twentieth was clipped off the page in silence. Walk every
            // page back out and count what it draws.
            for earned in [1, 16, 17, 48, 49, 100] {
                let spreads = BookPlan.stampSpreadCount(earned: earned)
                var drawn: [Int] = []
                for page in 0..<spreads {
                    for half in 0..<2 {
                        if let range = BookPlan.stampRange(spread: page, half: half, earned: earned) {
                            drawn += Array(range)
                        }
                    }
                }
                check("every earned stamp reaches a page, once",
                      drawn == Array(0..<earned), "\(earned) earned, drew \(drawn.count)")
                check("and no stamp page is printed empty",
                      (0..<spreads).allSatisfy { page in
                          (0..<2).contains { half in
                              !(BookPlan.stampRange(spread: page, half: half, earned: earned)?.isEmpty ?? true)
                          }
                      })
            }
            check("nothing earned, no stamps spread",
                  BookPlan.stampSpreadCount(earned: 0) == 0
                      && BookPlan.build(entries: store.myEntries, legs: store.legs,
                                        stamps: store.stamps.map { var s = $0; s.earnedOn = nil; return s })
                          .stampSpreadCount == 0)
        }

        print("— letters, from the other side —")
        do {
            let post = LoopbackLetterDropTransport(named: "checks-letters")
            post.erase()
            // Both phones off the same fixture, so they agree on the trip id
            // the letter box is keyed on.
            let his = TripStore(snapshot: CheckTrip.snapshot(),
                                sync: SyncCoordinator(transport: LoopbackSyncTransport(named: "checks-writer")),
                                letterPost: post, ritual: SilentRitualScheduler())
            his.participant = .writer
            his.writeTo(.one)
            his.letters = []

            let draft = his.startLetter(title: "On the city I grew up next to",
                                        condition: .place("Sài Gòn"))
            his.updateDraft(draft.id, paragraphs: ["Go to Bến Thành early."])
            check("a draft is not sealed", his.writerDrafts.count == 1 && his.sealedByWriter.isEmpty)

            await his.postLetters()
            let dropped = try? await post.collect(tripID: his.tripID, for: his.role, opening: nil)
            check("and a draft never travels", (dropped?.letters.count ?? 0) == 0)

            his.seal(draft.id)
            check("sealing is one-way", his.letters.first { $0.id == draft.id }?.isSealed == true)
            his.updateDraft(draft.id, title: "Changed my mind")
            check("and a sealed letter can't be edited",
                  his.letters.first { $0.id == draft.id }?.title == "On the city I grew up next to")

            await his.postLetters()

            // Her side of the same channel.
            let hers = TripStore(snapshot: CheckTrip.snapshot(),
                                 sync: SyncCoordinator(transport: LoopbackSyncTransport(named: "checks-her")),
                                 letterPost: post, ritual: SilentRitualScheduler())
            // Both sides share this machine's UserDefaults, so say which phone
            // this one is rather than inheriting whatever was saved last.
            hers.participant = .one
            hers.role = .one
            hers.letters = []
            hers.stamps = CheckTrip.stamps(start: hers.start)
            let arrived = await hers.collectLetters()
            check("it reaches her sealed", hers.letters.count == 1)
            check("and doesn't open in Chiang Mai", arrived.isEmpty && hers.letters[0].isOpen == false)

            // The type that carries it has nowhere to put a read receipt.
            let telltale = telltaleFields(of: SealedLetter(hers.letters[0], sealedAt: hers.now))
            check("the drop has no field for whether she read it", telltale.isEmpty, "\(telltale)")
            let posted = try? await post.collect(tripID: his.tripID, for: his.role, opening: nil)

            // Standing in Sài Gòn is what opens it — nothing else.
            // On the tap itself, and handed back for the stamp screen — not
            // left for the next wake to open with nobody looking.
            var opened: [Letter] = []
            if let sgn = hers.stamps.first(where: { $0.city == "Sài Gòn" }) {
                opened = hers.arrive(at: sgn)
            }
            check("arriving opens it", opened.count == 1 && hers.letters[0].isOpen)
            check("and nothing is left for the next wake", hers.openDueLetters().isEmpty)
            check("and she records where, for her own book",
                  hers.letters[0].openedPlace != nil)

            // Collecting again must not un-open it or duplicate it.
            await hers.collectLetters()
            check("a second collection is a no-op",
                  hers.letters.count == 1 && hers.letters[0].isOpen)

            // And nothing she does can travel back up the channel, asked to
            // post included. The whole drop, not a count of what's in it.
            await hers.postLetters()
            let after = try? await post.collect(tripID: his.tripID, for: his.role, opening: nil)
            check("her read state never reaches his drop",
                  posted?.letters.count == 1 && after == posted)

            // J9 · a place she has already passed is a dead condition.
            var moment = hers.letterMoment
            check("Sài Gòn is now spent",
                  !LetterCondition.place("Sài Gòn").canStillFire(moment))
            check("Seoul is still live",
                  LetterCondition.place("Seoul").canStillFire(moment))
            check("and yesterday is gone",
                  !LetterCondition.day(hers.dayNumber - 1).canStillFire(moment))
            check("\"next time she's online\" can never miss",
                  LetterCondition.nextOnline.canStillFire(moment))
            moment.justArrived = true
            check("and fires on arrival", LetterCondition.nextOnline.isMet(moment))

            // J10 · the one that never opened.
            let stranded = his.startLetter(title: "Never sent", condition: .place("Ninh Binh"))
            his.seal(stranded.id)
            // Wind his copy of the trip past its end, which is the only state
            // in which "never landed" is a fact rather than a prediction.
            his.setDayCount(1)
            check("a condition that never came true stays sealed",
                  his.undeliveredLetters.contains { $0.id == stranded.id })

            post.erase()
        }

        print("— the letter box is addressed —")
        do {
            let post = LoopbackLetterDropTransport(named: "checks-address")
            post.erase()

            func phone(_ box: String) -> TripStore {
                Storage.forget("dithoi.trip.v3")
                let store = TripStore(snapshot: CheckTrip.snapshot(),
                                      sync: SyncCoordinator(transport: {
                                          let b = LoopbackSyncTransport(named: box)
                                          b.latency = .zero
                                          b.erase()
                                          return b
                                      }()),
                                      letterPost: post,
                                      ritual: SilentRitualScheduler(),
                                      library: TripLibrary(key: "dithoi.library.\(box)"))
                store.letters = []
                return store
            }

            // One observer, writing to the second slot rather than the first —
            // which is the thing that could not be expressed at all before.
            let home = phone("checks-addr-home")
            home.participant = .writer
            home.writeTo(.two)
            let one = home.startLetter(title: "For the other one", condition: .nextOnline)
            home.seal(one.id)
            await home.postLetters()

            let addressee = phone("checks-addr-to")
            addressee.adopt(.two)
            await addressee.collectLetters()
            check("a letter reaches the traveller it was addressed to",
                  addressee.letters.count == 1, "got \(addressee.letters.count)")
            check("and the recipient is a real choice, not the first slot",
                  addressee.role == .two)

            let other = phone("checks-addr-not")
            other.adopt(.one)
            await other.collectLetters()
            check("the other traveller collects nothing at all",
                  other.letters.isEmpty, "got \(other.letters.count)")
            check("so there is nothing on her phone to hide",
                  !other.lettersVisible)
            check("while the phone that has one shows it",
                  addressee.lettersVisible)

            // Re-addressing sends the same sealed set somewhere else.
            home.writeTo(.one)
            await home.postLetters()
            await other.collectLetters()
            check("re-addressing delivers to the new phone", other.letters.count == 1)

            // A drop written before the box had addresses still opens, and reads
            // as post for the slot there was only one of.
            let legacy = """
            {"tripID":"\(home.tripID.uuidString)","letters":[],"updatedAt":0}
            """
            let decoded = try? JSONDecoder().decode(LetterDrop.self, from: Data(legacy.utf8))
            check("a drop posted before addresses still decodes", decoded != nil)
            check("and reads as post for the packed recipient",
                  decoded?.recipient == CheckTrip.letterRecipient)

            post.erase()
            Storage.forget("dithoi.trip.v3")
        }

        print("— the vault's key —")
        do {
            // None of this had coverage. `DocumentStore` imports UIKit, so it is
            // the one file `run-checks.sh` skips — and it was where the crypto
            // lived, which made the single unrecoverable failure in the app the
            // single unchecked one. The crypto is `DocumentCrypto` now, on its
            // own Keychain account so this never touches the app's real key.
            let crypto = DocumentCrypto(service: "com.lovedones.dithoi.checks",
                                        account: "checks-\(UUID().uuidString)")
            defer { crypto.discardKey() }

            let secret = Data("the photo page".utf8)
            let sealed = (try? crypto.seal(secret)) ?? Data()
            check("a scan seals", !sealed.isEmpty && sealed != secret)
            check("and opens again", (try? crypto.open(sealed)) == secret)

            // Sealing twice must reuse the key, not mint a second one over the
            // first. `existingOrFreshKey` returning a fresh key on every call
            // would pass a round-trip check inside one call and lose every file
            // written before it.
            let second = (try? crypto.seal(Data("the visa".utf8))) ?? Data()
            check("a second scan opens too",
                  (try? crypto.open(second)) == Data("the visa".utf8))
            check("and the first one still opens, so the key was not replaced",
                  (try? crypto.open(sealed)) == secret)

            // A read must never create a key. This is the one that mattered:
            // `key()` minted on any nil from `loadKey()`, and `loadKey()`
            // answered nil for every non-success status — so an unreachable
            // Keychain looked like a first run, a fresh key went in over the
            // real one, and every scan on the phone became noise. Silently.
            let empty = DocumentCrypto(service: "com.lovedones.dithoi.checks",
                                       account: "checks-empty-\(UUID().uuidString)")
            defer { empty.discardKey() }
            var openFailed = false
            do { _ = try empty.open(sealed) } catch { openFailed = true }
            check("opening with no key at all fails", openFailed)
            // Asked without `try?`, which turns an error into the same nil. "No
            // key yet" is the only status allowed to read as nil; everything
            // else has to throw, and that is what the whole fix rests on.
            var left = "an error"
            do { left = try empty.existingKey() == nil ? "none" : "a key" } catch {}
            check("and does not leave a key behind it, which is none and not an error", left == "none", left)

            // Bytes that were never sealed, and bytes sealed under a different
            // key, both have to come back as undecryptable rather than as
            // nothing — the screen says different things about the two.
            let stranger = DocumentCrypto(service: "com.lovedones.dithoi.checks",
                                          account: "checks-other-\(UUID().uuidString)")
            defer { stranger.discardKey() }
            _ = try? stranger.seal(Data("mine".utf8))
            var wrongKey: DocumentCrypto.Failure?
            do { _ = try stranger.open(sealed) } catch { wrongKey = error as? DocumentCrypto.Failure }
            check("somebody else's key cannot open this scan",
                  wrongKey == .undecryptable, "\(String(describing: wrongKey))")

            var garbage: DocumentCrypto.Failure?
            do { _ = try crypto.open(Data([0, 1, 2, 3])) } catch { garbage = error as? DocumentCrypto.Failure }
            check("and neither can rubbish", garbage == .undecryptable)
        }

        print("— changing hands empties the letterbox —")
        do {
            // `adopt(_:)` used to ask `traveller != role`, which is the right
            // question on a traveller's phone and the wrong one on the
            // observer's: there `role` is the traveller written *to*, and
            // `writeTo(_:)` moves it freely. So an observer writing to slot two,
            // tapping "traveller two", answered "nothing changed" — and became
            // that traveller still holding every letter they had written.
            //
            // The call site asked its own copy of the same wrong question, so it
            // skipped the confirmation as well. Both go through
            // `lettersBelongTo` now.
            func blank(_ box: String) -> TripStore {
                Storage.forget("dithoi.trip.v3")
                return TripStore(snapshot: CheckTrip.snapshot(),
                                 sync: SyncCoordinator(transport: {
                                     let b = LoopbackSyncTransport(named: box)
                                     b.latency = .zero
                                     b.erase()
                                     return b
                                 }()),
                                 letterPost: LoopbackLetterDropTransport(named: box),
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.\(box)"))
            }

            // An observer, writing to slot two, who then takes slot two.
            let home = blank("checks-hands-home")
            home.letters = []
            home.becomeObserver()
            home.writeTo(.two)
            let sealed = home.startLetter(title: "Sealed", condition: .day(40))
            home.seal(sealed.id)
            let draft = home.startLetter(title: "Still a draft", condition: .day(50))
            check("the writer has letters to lose",
                  home.letters.count == 2 && home.letters.contains { $0.id == draft.id })
            check("and the app knows they would be lost",
                  home.adoptionDiscardsLetters(becoming: Participant(.two)))

            home.adopt(.two)
            check("becoming the traveller you were writing to empties the box",
                  home.letters.isEmpty, "kept \(home.letters.count)")
            check("including the drafts, which were never posted anywhere",
                  !home.letters.contains { $0.id == draft.id })
            check("and the phone really is that traveller now",
                  !home.isObserver && home.role == .two)

            // An observer who wrote to *both* slots must not carry either set
            // across. This is the one the old guard could not even express.
            let both = blank("checks-hands-both")
            both.letters = []
            both.becomeObserver()
            both.writeTo(.one)
            both.seal(both.startLetter(title: "For one", condition: .day(10)).id)
            both.writeTo(.two)
            both.seal(both.startLetter(title: "For two", condition: .day(20)).id)
            check("the archive holds letters for both slots", both.letters.count == 2)
            both.adopt(.two)
            check("adopting one slot keeps neither slot's letters",
                  both.letters.isEmpty, "kept \(both.letters.count)")

            // The mirror: a traveller's received post must not become the
            // observer's outgoing set, or `postLetters` re-posts somebody else's
            // letters under a new address as if this phone had written them.
            let traveller = blank("checks-hands-back")
            check("the fixture arrives with post", !traveller.letters.isEmpty)
            check("and the app knows becoming the observer loses it",
                  traveller.adoptionDiscardsLetters(becoming: .writer))
            traveller.becomeObserver()
            check("going home empties the box too",
                  traveller.letters.isEmpty, "kept \(traveller.letters.count)")
            check("so there is nothing to re-post as your own",
                  traveller.sealedByWriter.isEmpty)

            // And the case that must *not* fire: re-picking who you already are
            // is not a change, so nothing is thrown away.
            let same = blank("checks-hands-same")
            let held = same.letters.count
            check("a phone that has not changed hands has something to keep", held > 0)
            check("and re-picking the same person is not a change",
                  !same.adoptionDiscardsLetters(becoming: same.participant))
            same.adopt(CheckTrip.letterRecipient)
            check("so re-adopting your own slot keeps every letter",
                  same.letters.count == held, "kept \(same.letters.count) of \(held)")

            // `ArrivalFlow.commitNames()` writes `participant` on every
            // continue, reversibly, so the flow can draw home mode before
            // anything is committed. A guard that compared against `participant`
            // would therefore read as "already them" by the time the
            // irreversible half ran — which is why the field is its own.
            let flow = blank("checks-hands-flow")
            let carried = flow.letters.count
            flow.participant = .writer                    // what commitNames does
            check("a reversible participant write does not empty the box",
                  flow.letters.count == carried)
            check("and the irreversible half still knows the box is not theirs",
                  flow.adoptionDiscardsLetters(becoming: .writer))
            flow.becomeObserver()                         // what commitSlot does
            check("so committing it empties the box after all", flow.letters.isEmpty)

            Storage.forget("dithoi.trip.v3")
        }

        print("— what it went on —")
        do {
            check("a guesthouse is a stay",
                  SpendCategory.inferred(from: "Guesthouse, Bangkok") == .stay)
            check("noodles are food",
                  SpendCategory.inferred(from: "Noodles at the market") == .food)
            // "orapin", "khao" and "soi" were the sample trip's guesthouse and
            // dinner, and filed anybody's spending by them.
            check("and the sample trip's words are gone",
                  SpendCategory.allCases.allSatisfy { category in
                      ["orapin", "khao", "soi"].allSatisfy { !category.keywords.contains($0) } })
            check("a bus is transport",
                  SpendCategory.inferred(from: "Bus to Pai") == .transport)
            check("temples are tickets",
                  SpendCategory.inferred(from: "Temples") == .tickets)
            check("and a shrug is everything else",
                  SpendCategory.inferred(from: "Untitled") == .other)

            let totals = store.spendByCategory
            check("categories add up to the spending",
                  near(totals.reduce(0) { $0 + $1.home }, store.spentHome, 0.01),
                  "\(store.homeTextRounded(totals.reduce(0) { $0 + $1.home })) vs \(store.homeTextRounded(store.spentHome))")
            check("and are ordered biggest first",
                  zip(totals, totals.dropFirst()).allSatisfy { $0.home >= $1.home })

            // A correction sticks; re-inference must not overwrite it.
            if let line = store.spending.first(where: { $0.note.contains("Guesthouse") }) {
                check("it was guessed as a stay", line.category == .stay && !line.categoryWasCorrected)
                store.correctCategory(.other, for: line.id)
                let corrected = store.expenses.first { $0.id == line.id }
                check("a correction wins over the guess", corrected?.category == .other)
                check("and is distinguishable from one", corrected?.categoryWasCorrected == true)
                store.correctCategory(.stay, for: line.id)
            }

            // Four nights in one guesthouse is four lines, not one.
            let ledgerBefore = store.expenses.count
            let stay = Expense(date: store.now, amount: 800, currency: .thb, payer: .one,
                               split: .evenly, note: "Baan Orapin", country: "Thailand")
            let written = store.addRepeating(stay, nights: 4)
            check("a four-night stay writes four lines", written.count == 4)
            check("each on its own night",
                  Set(written.map { store.dayNumber(for: $0.date) }).count == 4)
            check("and each with its own id", Set(written.map(\.id)).count == 4)
            check("the ledger grew by four", store.expenses.count == ledgerBefore + 4)
            for line in written { store.expenses.removeAll { $0.id == line.id } }
        }

        print("— correcting the ledger —")
        do {
            let spentBefore = store.spentHome
            let balanceBefore = store.netBalanceHome
            let typo = Expense(date: store.now, amount: 8_000, currency: .thb, payer: .one,
                               split: .evenly, note: "Meant to be 800", country: "Thailand")
            store.add(typo)
            check("a typo lands in the ledger", store.spentHome > spentBefore)

            // Editing keeps the id, so the other phone reads a correction
            // rather than a second expense.
            var fixed = typo
            fixed.amount = 800
            store.update(fixed)
            check("editing keeps the line's id",
                  store.expenses.filter { $0.id == typo.id }.count == 1)
            check("and the totals follow the corrected amount",
                  near(store.spentHome, spentBefore + store.inHome(800, from: .thb), 0.01))

            store.delete(typo.id)
            check("deleting leaves the spending", near(store.spentHome, spentBefore, 0.01))
            check("and the balance", near(store.netBalanceHome, balanceBefore, 0.01))
            check("but the record is still there, as a tombstone",
                  store.expenses.contains { $0.id == typo.id },
                  "a removal can't beat the other phone's copy on the next round")
            check("and nothing draws it", !store.expenses.live.contains { $0.id == typo.id })

            store.restore(typo.id)
            check("undo puts it back", store.expenses.live.contains { $0.id == typo.id })
            store.delete(typo.id)

            // What `SyncableRecord.deletedAt` was built for, and what nothing
            // had ever exercised: a delete on one phone against an edit on the
            // other, in the same round.
            let boxA = LoopbackSyncTransport(named: "checks-delete")
            let boxB = LoopbackSyncTransport(named: "checks-delete")
            boxA.latency = .zero; boxB.latency = .zero; boxA.erase()
            Storage.forget("dithoi.trip.checks-delete")
            let hers = TripStore(storeKey: nil,
                                 sync: SyncCoordinator(transport: boxA),
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-delete"))
            let his = TripStore(storeKey: nil, snapshot: hers.snapshot,
                                sync: SyncCoordinator(transport: boxB),
                                ritual: SilentRitualScheduler(),
                                library: TripLibrary(key: "dithoi.library.checks-delete"))
            his.role = .two

            let shared = Expense(date: hers.now, amount: 500, currency: .thb, payer: .one,
                                 split: .evenly, note: "Contested round", country: "Thailand")
            hers.add(shared)
            await hers.syncNow()
            await his.syncNow()
            check("both phones have the line",
                  his.expenses.live.contains { $0.id == shared.id })

            // He edits it; she deletes it, later.
            var hisEdit = shared
            hisEdit.amount = 700
            his.update(hisEdit)
            try? await Task.sleep(for: .milliseconds(20))
            hers.delete(shared.id)

            await his.syncNow()
            await hers.syncNow()
            await his.syncNow()

            check("the later delete beats the earlier edit",
                  !his.expenses.live.contains { $0.id == shared.id },
                  "his ledger still shows it")
            check("and both phones agree it's gone",
                  !hers.expenses.live.contains { $0.id == shared.id })
            check("without either of them losing the record",
                  hers.expenses.contains { $0.id == shared.id }
                      && his.expenses.contains { $0.id == shared.id })

            // The true negative. Without this, the check above would pass just
            // as happily if his edit had never reached the box at all — which
            // is how an assertion ends up proving nothing. Run it the other way
            // round and the later write must win again, in the other direction.
            try? await Task.sleep(for: .milliseconds(20))
            var laterEdit = shared
            laterEdit.amount = 900
            his.update(laterEdit)
            await his.syncNow()
            await hers.syncNow()
            check("and an edit later than the delete brings it back",
                  hers.expenses.live.first { $0.id == shared.id }?.amount == 900,
                  "so the winner is the later write, not always the delete")
            boxA.erase()

            // What the edit sheet will and won't reopen.
            check("a whole-unit spend is editable", typo.isEditable)
            check("a transfer is not — its id belongs to the settlement",
                  store.expenses.first { $0.kind == .transfer }?.isEditable == false)
            var fractional = typo
            fractional.amount = 12.5
            check("and neither is baht with cents, which the keypad can't type",
                  !fractional.isEditable)
        }

        print("— a switch is not a setting —")
        do {
            // The switches never sync, and settings merge as one blob on one
            // stamp. A toggle that stamped it would carry this phone's old
            // budget over the other phone's newer one.
            let boxA = LoopbackSyncTransport(named: "checks-switch")
            let boxB = LoopbackSyncTransport(named: "checks-switch")
            boxA.latency = .zero; boxB.latency = .zero; boxA.erase()
            let hers = TripStore(storeKey: nil,
                                 sync: SyncCoordinator(transport: boxA),
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-switch"))
            let his = TripStore(storeKey: nil, snapshot: hers.snapshot,
                                sync: SyncCoordinator(transport: boxB),
                                ritual: SilentRitualScheduler(),
                                library: TripLibrary(key: "dithoi.library.checks-switch"))
            his.role = .two
            await hers.syncNow()
            await his.syncNow()

            let stamp = his.settingsUpdatedAt
            his.features.letters.toggle()
            check("a toggled switch leaves the settings stamp alone",
                  his.settingsUpdatedAt == stamp)

            hers.budget = 3_000
            try? await Task.sleep(for: .milliseconds(20))
            his.features.letters.toggle()
            await hers.syncNow()
            await his.syncNow()
            await hers.syncNow()
            check("so her budget survives his later toggle",
                  his.budget == 3_000 && hers.budget == 3_000,
                  "hers \(hers.budget), his \(his.budget)")

            // The true negative: a real change of his, later, still wins.
            try? await Task.sleep(for: .milliseconds(20))
            his.budget = 5_000
            await his.syncNow()
            await hers.syncNow()
            check("while a later budget of his still wins", hers.budget == 5_000)
            boxA.erase()
        }

        print("— more than one trip —")
        do {
            let library = TripLibrary(key: "dithoi.library.checks")
            library.erase()
            let phone = TripStore(sync: SyncCoordinator(transport: LoopbackSyncTransport(named: "checks-shelf")),
                                  ritual: SilentRitualScheduler(), library: library)
            // The second slot, so "carries who is holding the phone" can't
            // pass by landing on the default.
            phone.participant = .two
            phone.adopt(.two)
            phone.letters = CheckTrip.letters(start: phone.start)
            phone.journal = CheckTrip.journal(start: phone.start)
            phone.hasOpened = true
            let firstID = phone.tripID
            let pagesBefore = phone.nightsWritten
            let lettersBefore = phone.letters.count

            check("one trip is live to start with", phone.isLive && library.isEmpty)

            phone.homeCurrency = .gbp
            phone.budget = 4_200
            let namesBefore = phone.names
            let featuresBefore = phone.features

            // The next trip is asked for, never implied: on a live trip it
            // does nothing until the close has happened.
            phone.beginNextTrip()
            check("a live trip isn't replaced without being closed",
                  phone.tripID == firstID && phone.isLive && library.isEmpty)

            phone.closeTrip()
            check("closing leaves the phone between trips",
                  !phone.isLive && phone.hasOpened && library.shelf.count == 1)
            phone.beginNextTrip()
            check("the old trip went to the shelf once", library.shelf.count == 1)
            check("and it kept its pages",
                  library.trip(firstID)?.summary.pageCount != nil && pagesBefore > 0)
            check("the new one has a different id", phone.tripID != firstID)
            check("and is empty", phone.journal.isEmpty && phone.expenses.isEmpty
                      && phone.itinerary.legs.isEmpty)
            check("and nobody packed it", phone.origin == .blank)
            check("and onboarding asks for it again", !phone.hasOpened && phone.tripName.isEmpty)
            check("the same people, holding the same phone",
                  phone.names == namesBefore && phone.participant == .two && phone.role == .two
                      && phone.lettersBelongTo == .two)
            check("the same money", phone.homeCurrency == .gbp && phone.budget == 4_200)
            check("the same switches", phone.features == featuresBefore)
            check("only one trip is live",
                  phone.isLive && library.shelf.allSatisfy { $0.summary.status == .archived })

            // An archived trip is the app it was, not a report about it.
            if let shelved = library.trip(firstID), let snapshot = TripSnapshot.decode(shelved.snapshot) {
                check("the frozen snapshot still has the journal",
                      snapshot.journal.count > 0)
                check("and the letters", snapshot.letters.count == lettersBefore)
                check("and its own trip id", snapshot.tripID == firstID)
            } else {
                check("the frozen snapshot decodes", false)
            }

            phone.closeTrip()
            check("closing stops it syncing", !phone.isLive)

            // The old version of this compared `phone.payload.expenses.count`
            // against itself plus the line just added — which is computed from
            // local state and so was true whether or not anything was pushed.
            // Ask the box what it is holding instead.
            let box = LoopbackSyncTransport(named: "checks-closed")
            box.latency = .zero
            box.erase()
            phone.sync.useForTesting(box)
            phone.add(Expense(date: phone.now, amount: 10, currency: .eur, payer: .one,
                              split: .evenly, note: "After closing", country: "Portugal"))
            await phone.syncNow()
            let pushed = try? await box.pull(tripID: phone.tripID)
            check("a closed trip never pushes", pushed == nil,
                  "the box holds \(pushed?.expenses.count ?? 0) lines from an archived trip")
            box.erase()
            check("and both trips are on the shelf", library.shelf.count == 2)
            library.erase()
        }

        print("— a store that can't write —")
        do {
            // Opening an archived trip means a second store holding somebody
            // else's frozen trip. Every @Published here saves on didSet, so
            // without a key that store would write the archive over the live
            // one on its first mutation — which is why the old snapshot-adopting
            // path was removed rather than wired up.
            let liveKey = "dithoi.trip.checks-readonly"
            Storage.forget(liveKey)
            let live = TripStore(storeKey: liveKey, snapshot: CheckTrip.snapshot(),
                                 sync: SyncCoordinator(transport: LoopbackSyncTransport(named: "checks-ro")),
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-ro"))
            live.tripName = "The live one"
            // Writes are coalesced now — a burst of mutations costs one encode
            // rather than one each — so ask for it rather than racing the timer.
            // `flushAndWait`, not `flush` and a sleep: `flush` dispatches and
            // returns, and 120 ms was a guess that failed the first time the
            // machine was busy building something else.
            _ = await live.flushAndWait()
            let saved = TripSnapshot.load(key: liveKey)
            check("a store with a key writes itself", saved?.tripName == "The live one")

            var frozen = live.snapshot
            frozen.tripName = "The archived one"
            frozen.closedOn = Date()
            let reader = TripStore(storeKey: nil, snapshot: frozen,
                                   sync: SyncCoordinator(transport: LoopbackSyncTransport(named: "checks-ro")),
                                   ritual: SilentRitualScheduler(),
                                   library: TripLibrary(key: "dithoi.library.checks-ro"))
            check("a store with no key opens the snapshot it was handed",
                  reader.tripName == "The archived one")
            check("and knows it isn't live", !reader.isLive && !reader.persists)

            reader.tripName = "Scribbled on"
            reader.expenses = []
            reader.flush()
            try? await Task.sleep(for: .milliseconds(120))
            check("and writing to it leaves the live trip alone",
                  TripSnapshot.load(key: liveKey)?.tripName == "The live one",
                  "got \(TripSnapshot.load(key: liveKey)?.tripName ?? "nothing")")
            check("and never wrote itself anywhere",
                  TripSnapshot.load(key: liveKey)?.expenses.isEmpty == false)

            Storage.forget(liveKey)
        }

        print("— what a closed trip lets you back into —")
        do {
            // The gates `ArchivedTripView` draws its browse rows behind. The
            // trail is unconditional; the other three ask the reopened trip
            // rather than the frozen summary, so a trip that never had a ledger
            // doesn't offer one.
            let packed = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                   ritual: SilentRitualScheduler())
            let reopened = TripStore(storeKey: nil, snapshot: packed.snapshot,
                                     ritual: SilentRitualScheduler())
            check("a reopened packed trip offers its book", reopened.hasBookToReopen)
            check("and its letters", reopened.lettersVisible)
            check("and its ledger", reopened.features.sharedLedger)

            // `.justTheMoney` prints nothing and carries no letters, so two of
            // the three rows have to disappear rather than open something empty.
            var thin = packed.snapshot
            thin.features = TripTemplate.justTheMoney.features
            thin.journal = []
            thin.letters = []
            let money = TripStore(storeKey: nil, snapshot: thin,
                                  ritual: SilentRitualScheduler())
            check("a trip that printed nothing doesn't offer a book", !money.hasBookToReopen)
            check("nor pages, when nobody wrote any", !money.hasPagesToReopen && money.pagesByCountry.isEmpty)
            // Pages somebody wrote before switching the books off are still
            // pages, but not a book: the row opened an empty one.
            money.journal = packed.journal
            check("written pages don't make a book of it", !money.hasBookToReopen)
            check("they are offered as pages", money.hasPagesToReopen)
            check("and a trip with its book offers only that", !reopened.hasPagesToReopen)
            let runs = money.pagesByCountry
            let read = runs.flatMap(\.pages)
            check("every page of theirs is there, from the first night, and nobody else's",
                  read.map(\.dayNumber) == money.myEntries.map(\.dayNumber).sorted()
                    && read.allSatisfy { $0.author == money.role } && read.count < money.journal.count,
                  "\(read.map(\.dayNumber))")

            // Thailand, the last night of the trip, which is inside no leg, and
            // a page past everything the plan covers.
            func page(_ day: Int) -> JournalEntry {
                JournalEntry(dayNumber: day, date: money.date(forDay: day), city: "", line: "Day \(day)",
                             tags: [], hasPhoto: false, author: money.role)
            }
            money.journal = [page(61), page(22), page(3), page(20)]
            check("in a run for each country",
                  money.pagesByCountry.map(\.country) == ["Thailand", "Vietnam", "South Korea"]
                    && money.pagesByCountry.map { $0.pages.map(\.dayNumber) } == [[3, 20], [22], [61]],
                  "\(money.pagesByCountry.map(\.country))")
            money.itinerary = ItineraryDocument(legs: [])
            check("and with no plan left they are still all there",
                  money.pagesByCountry.count == 1 && money.pagesByCountry[0].country == nil
                    && money.pagesByCountry[0].pages.count == 4)
            check("and one with no letters doesn't offer letters", !money.lettersVisible)
            check("but the ledger it did keep still opens", money.features.sharedLedger)

            // The failure branch. `ArchivedTripView` hides every row when the
            // blob won't decode, rather than opening an empty book under
            // somebody's name.
            check("a blob that isn't a trip opens nothing",
                  TripSnapshot.decode(Data("not a trip".utf8)) == nil)
            check("and neither does an empty one", TripSnapshot.decode(Data()) == nil)
        }

        print("— photos nobody points at —")
        do {
            let photos = PhotoStore(directoryName: "PruneCheck")
            let base = Storage.directory("PruneCheck")
            func put(_ id: String) {
                try? Data("jpeg".utf8).write(to: base.appendingPathComponent("\(id).jpg"))
                try? Data("jpeg".utf8).write(to: base.appendingPathComponent("\(id)-thumb.jpg"))
            }
            for id in ["live", "archived", "orphan-one", "orphan-two"] { put(id) }
            check("four photos on disk", photos.storedIDs.count == 4, "got \(photos.storedIDs)")

            let removed = photos.prune(keeping: ["live", "archived"])
            check("the orphans go", photos.storedIDs == ["live", "archived"],
                  "left \(photos.storedIDs)")
            check("and their thumbnails with them", removed == 4, "removed \(removed) files")
            check("what is still referenced stays", photos.exists("live") && photos.exists("archived"))

            // The trap. The shelf reopens closed books and draws their
            // photographs, so a keep-set built from the live journal alone would
            // delete the pictures out of every finished book — a far worse bug
            // than the leak it fixes.
            let library = TripLibrary(key: "dithoi.library.checks-prune")
            library.erase()
            let phone = TripStore(storeKey: nil, snapshot: store.snapshot,
                                  ritual: SilentRitualScheduler(), library: library)
            phone.journal = [JournalEntry(dayNumber: 1, date: phone.now, city: "Bangkok",
                                          line: "Live page", tags: [], hasPhoto: true,
                                          photoID: "live", author: phone.role)]

            var closed = phone.snapshot
            closed.tripID = UUID()
            closed.journal = [JournalEntry(dayNumber: 1, date: phone.now, city: "Lisbon",
                                           line: "Archived page", tags: [], hasPhoto: true,
                                           photoID: "archived", author: phone.role)]
            library.archive(TripSummary(id: closed.tripID, name: "Last year", start: closed.start,
                                        dayCount: 14, countries: ["Portugal"], pageCount: 2,
                                        nightsAway: 13, stampsEarned: 0, stampsTotal: 0,
                                        spentHome: 0, homeCurrency: .eur, lettersDelivered: 0,
                                        lettersSealed: 0, status: .archived, closedOn: phone.now,
                                        printedOn: nil, lastSyncedAt: nil),
                            snapshot: (try? JSONEncoder().encode(closed)) ?? Data())

            check("the keep-set reaches onto the shelf",
                  phone.referencedPhotoIDs == ["live", "archived"],
                  "got \(phone.referencedPhotoIDs)")

            // And the same trap one collection over. A moment carries a
            // photograph exactly as a page does, so the keep-set has to walk
            // both — in the live trip *and* in every snapshot on the shelf.
            // Doing only the live half kills the pictures on the first launch
            // after a trip closes, which is when the book is being printed.
            for id in ["moment-live", "moment-archived"] { put(id) }
            phone.addMoment(note: "The noodle stall with no name", photoID: "moment-live")

            var closedWithMoment = closed
            closedWithMoment.moments = [Moment(capturedAt: phone.now, dayNumber: 3, city: "Lisbon",
                                               note: "The tiles on that wall", hasPhoto: true,
                                               photoID: "moment-archived")]
            library.erase()
            library.archive(TripSummary(id: closedWithMoment.tripID, name: "Last year",
                                        start: closedWithMoment.start,
                                        dayCount: 14, countries: ["Portugal"], pageCount: 2,
                                        nightsAway: 13, stampsEarned: 0, stampsTotal: 0,
                                        spentHome: 0, homeCurrency: .eur, lettersDelivered: 0,
                                        lettersSealed: 0, status: .archived, closedOn: phone.now,
                                        printedOn: nil, lastSyncedAt: nil),
                            snapshot: (try? JSONEncoder().encode(closedWithMoment)) ?? Data())

            check("a moment's photograph is kept, here and on the shelf",
                  phone.referencedPhotoIDs
                      == ["live", "archived", "moment-live", "moment-archived"],
                  "got \(phone.referencedPhotoIDs.sorted())")
            check("so a prune leaves all four alone",
                  photos.prune(keeping: phone.referencedPhotoIDs) == 0,
                  "left \(photos.storedIDs.sorted())")

            // Deleting one is a real delete — a moment has no merge to lose, so
            // it has no reason to leave a tombstone behind. Once the record is
            // gone the photograph stops being referenced, and the next prune
            // is what actually reclaims it.
            let doomed = phone.moments.first
            phone.deleteMoment(doomed?.id ?? UUID())
            check("deleting a moment removes the record, not tombstones it",
                  phone.moments.isEmpty, "\(phone.moments.count) left")
            check("and its photograph stops being referenced",
                  !phone.referencedPhotoIDs.contains("moment-live"),
                  "\(phone.referencedPhotoIDs.sorted())")
            // The undo window. The file is the prune's to take, not the
            // delete's — so for ten seconds it is still there to come back to.
            check("but the photograph is still on disk until a prune",
                  photos.storedIDs.contains("moment-live"), "\(photos.storedIDs.sorted())")
            if let doomed {
                check("undo puts the same moment back",
                      phone.restoreMoment(doomed)
                          && phone.moments.map(\.id) == [doomed.id]
                          && phone.moments.first?.photoID == "moment-live"
                          && phone.moments.first?.note == doomed.note)
                check("and a second undo adds nothing",
                      !phone.restoreMoment(doomed) && phone.moments.count == 1)
                check("so the prune spares it again",
                      photos.prune(keeping: phone.referencedPhotoIDs) == 0
                          && photos.storedIDs.contains("moment-live"))
                phone.deleteMoment(doomed.id)
            }
            // `prune` counts files, and a photograph is two — itself and its
            // thumbnail — so the assertion is about the id, not the number.
            let reclaimed = photos.prune(keeping: phone.referencedPhotoIDs)
            check("once the offer is gone, the prune takes the file",
                  reclaimed > 0 && !photos.storedIDs.contains("moment-live"),
                  "\(reclaimed) files, left \(photos.storedIDs.sorted())")
            library.erase()
            photos.eraseAll()
            check("and erasing leaves nothing behind", photos.storedIDs.isEmpty)
        }

        print("— a letter opens once, and in the right place —")
        do {
            let hers = TripStore(storeKey: nil, snapshot: store.snapshot,
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-open"))
            hers.participant = .one
            hers.letters = []
            hers.stamps = CheckTrip.stamps(start: hers.start)

            // A draft has no business being openable. `arrive(at:)` reaches
            // `open(letterNumber:)` directly, so a stamp pointing at one used to
            // mark a letter that was still being written as read.
            let draft = Letter(number: 90, title: "Still writing this", writtenOn: hers.now,
                               condition: .nextOnline, hint: "", paragraphs: [],
                               signature: "", sealedAt: nil)
            hers.letters = [draft]
            hers.open(letterNumber: 90, place: "Bangkok")
            check("an unsealed letter can't be opened", hers.letters[0].isOpen == false)

            hers.letters = [{ var sealed = draft; sealed.sealedAt = hers.now; return sealed }()]
            hers.open(letterNumber: 90, place: "Bangkok")
            check("and a sealed one can", hers.letters[0].isOpen)

            // The observer is shown the trail too, so the same path is reachable
            // on the phone that wrote the letters.
            let his = TripStore(storeKey: nil, snapshot: store.snapshot,
                                ritual: SilentRitualScheduler(),
                                library: TripLibrary(key: "dithoi.library.checks-open"))
            his.participant = .writer
            his.letters = [{ var sealed = draft; sealed.sealedAt = his.now; return sealed }()]
            his.open(letterNumber: 90, place: "Bangkok")
            check("and the one who wrote it can't open it on her behalf",
                  his.letters[0].isOpen == false)

            // Where the condition was met, not where the plan says she is. A
            // letter keyed to Hội An fires on the stamp; the itinerary can have
            // her somewhere else that day, and her book records the place.
            let far = TripStore(storeKey: nil, snapshot: store.snapshot,
                                ritual: SilentRitualScheduler(),
                                library: TripLibrary(key: "dithoi.library.checks-open"))
            far.participant = .one
            far.stamps = CheckTrip.stamps(start: far.start)
            if let hoiAn = far.stamps.first(where: { $0.city == "Hội An" }) {
                far.letters = [Letter(number: 91, title: "For Hội An", writtenOn: far.now,
                                      condition: .place("Hội An"), hint: "", paragraphs: [],
                                      signature: "", sealedAt: far.now)]
                let opened = far.arrive(at: hoiAn)
                check("a letter records the place that opened it",
                      opened.first?.openedPlace == "Hội An",
                      "got \(opened.first?.openedPlace ?? "nothing") while standing in \(far.currentCity)")
            } else {
                check("Hội An is a stamp on this trip", false)
            }
        }

        print("— a trip nobody packed comes with nothing —")
        do {
            let blank = TripStore(storeKey: nil,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-blankcontent"))
            check("no day plans", blank.dayPlans.isEmpty)
            check("no papers", blank.documents.isEmpty)
            check("no show-this cards", blank.showCards.isEmpty)
            check("and no sharing rules", blank.sharingRules.isEmpty)
            check("while the packed one has all four",
                  !store.dayPlans.isEmpty && !store.documents.isEmpty
                      && !store.showCards.isEmpty && !store.sharingRules.isEmpty)

            // Starting a second trip from a packed one must not carry the first
            // one's papers into the second one's country.
            let phone = TripStore(storeKey: nil, snapshot: store.snapshot,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-blankcontent"))
            phone.hasOpened = true
            let cardsBefore = phone.orderedShowCards
            phone.closeTrip()
            phone.beginNextTrip()
            check("and a new trip doesn't inherit the last one's papers or plans",
                  phone.documents.isEmpty && phone.dayPlans.isEmpty)
            // The cards are for whoever reads them, not for a country.
            check("but it keeps the show-this cards, in order",
                  phone.orderedShowCards.map(\.english) == cardsBefore.map(\.english)
                      && !cardsBefore.isEmpty)
            check("as new records, so no tombstone on the other phone can take them",
                  Set(phone.showCards.map(\.id)).isDisjoint(with: cardsBefore.map(\.id))
                      && phone.showCards.allSatisfy { !$0.isDeleted && $0.updatedAt > .distantPast })

            // These travel in the snapshot, so an archived trip still opens with
            // the papers it had.
            let reopened = TripStore(storeKey: nil, snapshot: store.snapshot,
                                     ritual: SilentRitualScheduler(),
                                     library: TripLibrary(key: "dithoi.library.checks-blankcontent"))
            check("but an archived trip keeps its own",
                  reopened.documents.count == store.documents.count
                      && reopened.dayPlans.count == store.dayPlans.count)
        }

        print("— putting a trip away —")
        do {
            let library = TripLibrary(key: "dithoi.library.checks-shelving")
            library.erase()
            let phone = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                  ritual: SilentRitualScheduler(), library: library)
            phone.hasOpened = true

            var blank = phone.summary
            blank.countries = []
            blank.pageCount = 0
            blank.kilometres = 0
            blank.moments = nil
            blank.dayCount = 61
            check("an empty trip's line is its length and nothing else",
                  blank.shelvedLine == "61 days", blank.shelvedLine)
            blank.dayCount = 1
            check("and one day is a day", blank.shelvedLine == "1 day", blank.shelvedLine)

            var full = blank
            full.dayCount = 61
            full.countries = ["Thailand", "Laos", "Thailand"]
            full.kilometres = 4_212
            full.pageCount = 38
            full.moments = 12
            check("a country entered twice is one country",
                  full.shelvedLine == "61 days · 2 countries · 4,212 km · 38 pages · 12 moments",
                  full.shelvedLine)

            // The two new fields are the first added since shelves were
            // written, and `TripSummary` decodes synthetically: a missing
            // non-optional key throws, and the whole shelf goes with it.
            if let encoded = try? JSONEncoder().encode(full),
               var object = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any] {
                object["kilometres"] = nil
                object["moments"] = nil
                let stripped = try? JSONSerialization.data(withJSONObject: object)
                let old = stripped.flatMap { try? JSONDecoder().decode(TripSummary.self, from: $0) }
                check("a summary frozen before kilometres and moments still opens",
                      old != nil && old?.kilometres == nil && old?.moments == nil)
                check("and says nothing it doesn't know",
                      old?.shelvedLine == "61 days · 2 countries · 38 pages", old?.shelvedLine ?? "nil")
            } else {
                check("a summary encodes", false)
            }

            check("nothing has landed before anything is closed", phone.justShelved == nil)
            let id = phone.tripID
            phone.closeTrip()
            check("closing names the trip for the shelf to land", phone.justShelved == id)
            check("the landing is taken once", phone.takeJustShelved() == id)
            check("and only once", phone.takeJustShelved() == nil)
            check("the shelved summary carries the moments",
                  library.trip(id)?.summary.moments == phone.moments.count)

            let other = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                  ritual: SilentRitualScheduler(), library: library)
            other.hasOpened = true
            other.beginNextTrip(discarding: true)
            check("throwing a trip away lands nothing", other.justShelved == nil)
            library.erase()
        }

        print("— the next trip, where to first —")
        do {
            func steps(observer: Bool = false, returning: Bool = false,
                       traveller: Bool = false, changing: Bool = false) -> [SetupStep] {
                SetupStep.steps(for: SetupContext(isObserver: observer, isPacked: false,
                                                  invites: false, returning: returning,
                                                  returningTraveller: traveller,
                                                  changingWho: changing))
            }
            check("a first launch asks who first",
                  steps() == [.hello, .who, .dates, .itinerary], "\(steps())")
            check("a returning traveller is asked where next",
                  steps(returning: true, traveller: true) == [.destination, .dates, .itinerary],
                  "\(steps(returning: true, traveller: true))")
            check("and who only once they say it changed",
                  steps(returning: true, traveller: true, changing: true)
                      == [.destination, .who, .dates, .itinerary])
            check("a returning observer is asked nothing about the trip",
                  steps(observer: true, returning: true) == [.who, .writingTo, .inside])
            // Switching to the observer on the `who` step, after the flow
            // captured a returning traveller: everything up to and including
            // the step on screen has to stay where it was.
            let before = steps(returning: true, traveller: true, changing: true)
            let after = steps(observer: true, returning: true, traveller: true, changing: true)
            let onScreen = before.firstIndex(of: .who) ?? 0
            check("becoming the observer halfway moves nothing behind the index",
                  Array(after.prefix(onScreen + 1)) == Array(before.prefix(onScreen + 1)),
                  "\(before) → \(after)")

            check("Thailand spends baht", Currency.likely(forCountry: "Thailand") == .thb)
            check("south korea spends won, however it is typed",
                  Currency.likely(forCountry: "south korea") == .krw)
            check("Portugal spends euros", Currency.likely(forCountry: "Portugal") == .eur)
            check("Japan spends yen, now there is a yen",
                  Currency.likely(forCountry: "Japan") == .jpy)
            check("Laos spends kip", Currency.likely(forCountry: "Laos") == .lak)
            check("Bulgaria spends euros, since 2026",
                  Currency.likely(forCountry: "Bulgaria") == .eur)
            check("and a country with no rate here gets no guess",
                  Currency.likely(forCountry: "Bhutan") == nil
                      && Currency.likely(forCountry: "Atlantis") == nil)

            let library = TripLibrary(key: "dithoi.library.checks-nexttrip")
            library.erase()
            let phone = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                  ritual: SilentRitualScheduler(), library: library)
            phone.hasOpened = true
            phone.budget = 4_200
            phone.homeCurrency = .gbp
            let allergy = phone.addShowCard(native: "Tôi bị dị ứng đậu phộng",
                                            english: "I am allergic to peanuts",
                                            shortName: "Peanut allergy")
            phone.closeTrip()
            phone.beginNextTrip()
            check("an empty trip suggests no name", phone.suggestedTripName == nil)
            let yy = "'" + phone.start.text("yy")
            _ = phone.addLeg(country: "Thailand", currency: .thb, firstStop: "Bangkok", nights: 4)
            check("one country names the trip after it",
                  phone.suggestedTripName == "Thailand \(yy)", phone.suggestedTripName ?? "nil")
            _ = phone.addLeg(country: "Laos", currency: .thb, firstStop: "Luang Prabang", nights: 4)
            _ = phone.addLeg(country: "Thailand", currency: .thb, firstStop: "Chiang Mai", nights: 4)
            check("a country entered twice is named once",
                  phone.suggestedTripName == "Thailand & Laos \(yy)", phone.suggestedTripName ?? "nil")
            _ = phone.addLeg(country: "Vietnam", currency: .vnd, firstStop: "Hanoi", nights: 4)
            check("and three or more say so",
                  phone.suggestedTripName == "Thailand, Laos & more \(yy)", phone.suggestedTripName ?? "nil")

            let carried = phone.carriedOver
            let card = carried.cards.first { $0.shortName == allergy.shortName }
            check("the card came over under a new id",
                  card != nil && card?.id != allergy.id)
            var choice = TripStore.CarryChoice()
            choice.budget = false
            choice.currency = false
            choice.features = false
            if let card { choice.droppedCards = [card.id] }
            phone.applyCarry(choice, from: carried)
            check("declining the money leaves a blank trip's",
                  phone.budget == 0 && phone.homeCurrency == .eur)
            check("declining the switches leaves init's",
                  phone.features == TripTemplate.someonesLeaving.features)
            check("a declined card is tombstoned, not removed",
                  phone.showCards.first { $0.id == card?.id }?.isDeleted == true)
            let settingsStamp = phone.settingsUpdatedAt
            phone.applyCarry(choice, from: carried)
            check("applying the same choice twice writes nothing",
                  phone.settingsUpdatedAt == settingsStamp)
            phone.applyCarry(TripStore.CarryChoice(), from: carried)
            check("and ticking them again gives it all back",
                  phone.budget == 4_200 && phone.homeCurrency == .gbp
                      && phone.features == carried.features
                      && phone.showCards.first { $0.id == card?.id }?.isDeleted == false)
            library.erase()
        }

        print("— a trip sketched ahead —")
        do {
            let library = TripLibrary(key: "dithoi.library.checks-plan")
            library.erase()
            let live = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                 ritual: SilentRitualScheduler(), library: library)
            live.hasOpened = true
            live.budget = 4_200
            live.homeCurrency = .gbp
            let liveEnd = live.end

            let plan = live.makePlan()
            check("a live trip can sketch the next one", plan != nil && library.plan != nil)
            check("which is saved the moment it exists, as planned",
                  library.plan?.summary.status == .planned)
            check("and there is one at a time", live.makePlan() == nil)
            if let plan {
                check("it carries who everybody is and the money",
                      plan.names == live.names && plan.participant == live.participant
                          && plan.budget == 4_200 && plan.homeCurrency == .gbp)
                check("and starts the day after this trip ends",
                      Calendar.trip.days(from: liveEnd, to: plan.start) == 1)
                check("with nothing private in it",
                      plan.journal.isEmpty && plan.letters.isEmpty && plan.documents.isEmpty
                          && plan.moments.isEmpty && plan.expenses.isEmpty)
                check("and it cannot write the live trip's files", !plan.persists)

                // The reason it has to be keyless: a store with a key prunes
                // the scans against its own documents, which here are none.
                //
                // Written straight to disk, not through the seal: this is about
                // names, and the seal goes to this Mac's Keychain for a key.
                let passport = UUID()
                try? Data("sealed".utf8).write(to: Storage.directory("Documents")
                    .appendingPathComponent("\(passport.uuidString)-000.scan"))
                try? Data("jpeg".utf8).write(to: Storage.directory("Photos")
                    .appendingPathComponent("plan-photo.jpg"))
                plan.pruneOrphanedScans()
                plan.pruneOrphanedPhotos()
                check("editing a plan never prunes a scan", ScanVault.shared.pageCount(for: passport) == 1)
                check("nor a photograph", PhotoStore.shared.exists("plan-photo"))
                ScanVault.shared.deleteAll(for: passport)
                PhotoStore.shared.delete("plan-photo")

                plan.tripName = "Vietnam, slowly"
                plan.setDayCount(14)
                _ = plan.addLeg(country: "Vietnam", currency: .vnd, firstStop: "Hội An", nights: 5)
                plan.savePlan()
            }

            let reread = TripLibrary(key: "dithoi.library.checks-plan")
            check("a plan survives a relaunch",
                  reread.plan?.summary.name == "Vietnam, slowly" && reread.plan?.summary.dayCount == 14)
            check("and the shelf beside it is untouched", reread.shelf.isEmpty)

            let observer = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                     ritual: SilentRitualScheduler(),
                                     library: TripLibrary(key: "dithoi.library.checks-plan-observer"))
            observer.participant = .writer
            check("the observer sketches nothing", observer.makePlan() == nil)

            check("the countdown says today", TripStore.countdown(days: 0) == "today")
            check("tomorrow", TripStore.countdown(days: 1) == "tomorrow")
            check("and a date that went by, plainly",
                  TripStore.countdown(days: -3) == "was due 3 days ago"
                      && TripStore.countdown(days: 43) == "in 43 days")

            // Starting something else keeps the plan for later.
            let firstID = live.tripID
            live.closeTrip()
            live.beginNextTrip(usingPlan: false)
            check("starting something else keeps the plan",
                  library.plan != nil && live.legs.isEmpty && live.tripName.isEmpty)

            // And the plan, when it goes live, is the trip.
            let other = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                  ritual: SilentRitualScheduler(), library: library)
            other.hasOpened = true
            let planID = library.plan.flatMap { TripSnapshot.decode($0.snapshot)?.tripID }
            other.closeTrip()
            other.beginNextTrip()
            check("starting the plan takes its name, dates and itinerary",
                  other.tripName == "Vietnam, slowly" && other.dayCount == 14
                      && other.legs.map(\.country) == ["Vietnam"])
            check("and its money", other.budget == 4_200 && other.homeCurrency == .gbp)
            check("under a new trip id", other.tripID != planID && other.tripID != firstID)
            check("and the plan is gone", library.plan == nil)
            check("and it still goes through onboarding", !other.hasOpened)

            // Throwing the current trip away makes the plan next, too.
            let again = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                  ritual: SilentRitualScheduler(), library: library)
            again.hasOpened = true
            if let sketch = again.makePlan() {
                sketch.tripName = "Somewhere else"
                sketch.savePlan()
            }
            again.beginNextTrip(discarding: true)
            check("throwing a trip away makes the plan next",
                  again.tripName == "Somewhere else" && library.plan == nil)

            library.erase()
            check("erasing the library takes the plan", TripLibrary(key: "dithoi.library.checks-plan").plan == nil)
        }

        print("— throwing a trip away —")
        do {
            let library = TripLibrary(key: "dithoi.library.checks-discard")
            library.erase()
            let phone = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                  ritual: SilentRitualScheduler(), library: library)
            phone.hasOpened = true
            let firstID = phone.tripID
            phone.beginNextTrip(discarding: true)
            check("discarding shelves nothing", library.isEmpty)
            check("and leaves a new, empty trip for onboarding",
                  phone.tripID != firstID && phone.isLive && !phone.hasOpened
                      && phone.expenses.isEmpty && phone.letters.isEmpty && phone.documents.isEmpty)
            library.erase()
        }

        print("— home cannot drop a pin —")
        section: do {
            // The observer's phone draws the trail, which is the whole point of
            // the tab — and it drew "I'm standing in it" with it. Nothing in the
            // model refused, so a pin dropped from a kitchen in Utrecht earned
            // the stamp, opened the letter sealed to that city, added its leg to
            // the distance and synced all three to both other phones. Hiding the
            // button is the courtesy; this is the guarantee.
            let home = TripStore(storeKey: nil, snapshot: store.snapshot,
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-observer"))
            home.participant = .writer
            home.writeTo(.one)

            guard let next = home.nextStamp else {
                check("there was a stamp left to earn", false)
                break section
            }
            let earnedBefore = home.earnedStamps.count
            let openBefore = home.letters.filter(\.isOpen).count
            let letters = home.arrive(at: next)

            check("the observer's arrival earns nothing", letters.isEmpty)
            check("and the trail does not move",
                  home.earnedStamps.count == earnedBefore,
                  "\(earnedBefore) -> \(home.earnedStamps.count)")
            check("and no letter opens with it",
                  home.letters.filter(\.isOpen).count == openBefore)

            // Same phone, same slot, one field different — otherwise this
            // proves only that `next` was unearnable to begin with.
            let travelling = TripStore(storeKey: nil, snapshot: store.snapshot,
                                       ritual: SilentRitualScheduler(),
                                       library: TripLibrary(key: "dithoi.library.checks-observer"))
            travelling.participant = .one
            travelling.role = .one
            if let sameStamp = travelling.nextStamp {
                travelling.arrive(at: sameStamp)
                check("while a traveller standing there earns it",
                      travelling.earnedStamps.count == earnedBefore + 1)
            } else {
                check("the traveller had the same stamp ahead of them", false)
            }

            // `setBy` is `role`, and in home mode `role` is the traveller being
            // written *to* — so an observer's meeting point would arrive on both
            // phones over one of their names.
            let meetingBefore = home.meetingPoint.updatedAt
            home.setMeetingPoint(MeetingPoint(place: "The kitchen", detail: "by the kettle",
                                              localScript: "", setAt: home.now))
            check("and cannot set the meeting point either",
                  home.meetingPoint.updatedAt == meetingBefore
                      && home.meeting.place != "The kitchen",
                  home.meeting.place)
        }

        print("— writing a day —")
        do {
            let writing = TripStore(storeKey: nil, snapshot: store.snapshot,
                                    ritual: SilentRitualScheduler(),
                                    library: TripLibrary(key: "dithoi.library.checks-plans"))
            // Day 20 is inside the trip and `SampleTrip` says nothing about it,
            // so this is the mint-a-plan branch rather than the edit-one branch.
            check("day 20 starts blank", writing.plan(forDay: 20) == nil)

            writing.setBlurb("Slow morning, then the ferry.", forDay: 20)
            check("writing a sentence makes a day", writing.plan(forDay: 20)?.blurb.isEmpty == false)
            check("and it is stamped, so it can win a merge",
                  (writing.plan(forDay: 20)?.updatedAt ?? .distantPast) > .distantPast)
            check("and it knows which city it was written about",
                  writing.plan(forDay: 20)?.city == writing.city(forDay: 20),
                  writing.plan(forDay: 20)?.city ?? "—")

            let first = writing.addItem(time: "07:30", title: "Coffee", note: "", toDay: 20)
            writing.addItem(time: "14:00", title: "Ferry", note: "Buy the ticket at the pier", toDay: 20)
            check("hours go on the day", writing.plan(forDay: 20)?.items.count == 2)

            writing.addItem(time: "after dark", title: "Night market", note: "", toDay: 20)
            writing.addItem(time: "7am", title: "Sunrise", note: "", toDay: 20)
            writing.addItem(time: "12:30 pm", title: "Lunch", note: "", toDay: 20)
            check("and are read in the order the day happens",
                  writing.plan(forDay: 20)?.orderedItems.map(\.title)
                      == ["Sunrise", "Coffee", "Lunch", "Ferry", "Night market"],
                  "\(writing.plan(forDay: 20)?.orderedItems.map(\.title) ?? [])")
            check("without rewriting the order they were written in",
                  writing.plan(forDay: 20)?.items.first?.title == "Coffee")
            check("and a time that isn't one sorts nowhere rather than at midnight",
                  PlanItem(time: "25:00", title: "", note: "").minutes == nil
                  && PlanItem(time: "12am", title: "", note: "").minutes == 0
                  && PlanItem(time: "19.15", title: "", note: "").minutes == 19 * 60 + 15)
            for item in writing.plan(forDay: 20)?.items ?? [] where item.time != "07:30" && item.time != "14:00" {
                writing.removeItem(item.id, fromDay: 20)
            }

            writing.removeItem(first.id, fromDay: 20)
            check("and removed", writing.plan(forDay: 20)?.items.count == 1)

            // An occasion of "" would draw a blank chip on B3, which is a
            // different claim from having no occasion at all.
            writing.setOccasion("   ", forDay: 20)
            check("an empty occasion is no occasion", writing.plan(forDay: 20)?.occasion == nil)
            writing.setOccasion("Songkran", forDay: 20)
            check("and a real one sticks", writing.plan(forDay: 20)?.occasion == "Songkran")

            writing.clearPlan(forDay: 20)
            check("clearing it stops it drawing", writing.plan(forDay: 20) == nil)
            check("but keeps the record, so the clear can beat an edit",
                  writing.dayPlans.contains { $0.dayNumber == 20 })
            writing.setBlurb("Changed our minds.", forDay: 20)
            check("and writing in it again brings it back",
                  writing.plan(forDay: 20)?.blurb == "Changed our minds.")
            check("without minting a second record for the same day",
                  writing.dayPlans.filter { $0.dayNumber == 20 }.count == 1)

            // Two phones, one box. The plans and the cards are on the payload
            // now, which is what the sharing screen has always said.
            let boxA = LoopbackSyncTransport(named: "checks-plans")
            let boxB = LoopbackSyncTransport(named: "checks-plans")
            boxA.latency = .zero; boxB.latency = .zero; boxA.erase()
            let hers = TripStore(storeKey: nil, snapshot: store.snapshot,
                                 sync: SyncCoordinator(transport: boxA),
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-plans"))
            let his = TripStore(storeKey: nil, snapshot: hers.snapshot,
                                sync: SyncCoordinator(transport: boxB),
                                ritual: SilentRitualScheduler(),
                                library: TripLibrary(key: "dithoi.library.checks-plans"))
            hers.role = .one
            his.role = .two

            hers.setBlurb("Her idea for day 21.", forDay: 21)
            his.setBlurb("His idea for day 22.", forDay: 22)
            await hers.syncNow()
            await his.syncNow()
            await hers.syncNow()

            check("a day written on one phone reaches the other",
                  his.plan(forDay: 21)?.blurb == "Her idea for day 21.")
            check("and both edits survive the round",
                  hers.plan(forDay: 22)?.blurb == "His idea for day 22."
                      && hers.plan(forDay: 21)?.blurb == "Her idea for day 21.")

            // The one the tombstone exists for.
            his.setBlurb("His second thoughts.", forDay: 21)
            try? await Task.sleep(for: .milliseconds(20))
            hers.clearPlan(forDay: 21)
            await his.syncNow()
            await hers.syncNow()
            await his.syncNow()
            check("a later clear beats an earlier edit", his.plan(forDay: 21) == nil,
                  his.plan(forDay: 21)?.blurb ?? "")
            await hers.syncNow()
            await his.syncNow()
            check("and does not walk back in on the next round",
                  his.plan(forDay: 21) == nil && hers.plan(forDay: 21) == nil)
        }

        print("— the cards they hand over —")
        do {
            // A clock that moves when it's told to, so "later" can be asked for.
            var cardClock = Date()
            let cards = TripStore(storeKey: nil, snapshot: store.snapshot, clock: { cardClock },
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-cards"))
            check("the packed trip ships five", cards.orderedShowCards.count == 5)
            check("with the address first", cards.orderedShowCards.first?.shortName == "address")
            // Seeded cards were all `index: 0` before this, which sorted by
            // nothing at all once a merge had shuffled the array.
            check("and every card in its own slot",
                  Set(cards.orderedShowCards.map(\.index)).count == 5,
                  "\(cards.orderedShowCards.map(\.index))")

            let written = cards.addShowCard(native: "Tôi bị dị ứng đậu phộng",
                                            english: "I have a peanut allergy.",
                                            shortName: "peanuts vn")
            check("a written card goes on the end",
                  cards.orderedShowCards.last?.id == written.id)
            check("and is stamped", written.updatedAt > .distantPast)

            cards.moveShowCards(from: IndexSet(integer: 5), to: 0)
            check("reordering puts it first", cards.orderedShowCards.first?.id == written.id)
            check("and renumbers rather than reshuffling an array",
                  cards.orderedShowCards.map(\.index) == Array(0..<6),
                  "\(cards.orderedShowCards.map(\.index))")

            cards.deleteShowCard(written.id)
            check("deleting one stops it drawing",
                  !cards.orderedShowCards.contains { $0.id == written.id })
            check("but keeps the record", cards.showCards.contains { $0.id == written.id })

            // Which is what lets the hold menu's delete go straight through with
            // a banner behind it rather than a dialog in front of it. The fresh
            // stamp is the load-bearing half: without it the other phone's
            // tombstone is the later write and merges the card back out.
            let tombstoned = cards.showCards.first { $0.id == written.id }?.updatedAt ?? .distantFuture
            cardClock.addTimeInterval(60)
            cards.restoreShowCard(written.id)
            check("and taking it back puts it where it was",
                  cards.orderedShowCards.first?.id == written.id,
                  "\(cards.orderedShowCards.map(\.shortName))")
            check("with a stamp later than the delete's, so the merge keeps it",
                  (cards.showCards.first { $0.id == written.id }?.updatedAt ?? .distantPast) > tombstoned)
            cards.deleteShowCard(written.id)

            // Two phones again, because a card written in Hanoi is no use on
            // the phone that isn't holding it.
            let boxA = LoopbackSyncTransport(named: "checks-cards")
            let boxB = LoopbackSyncTransport(named: "checks-cards")
            boxA.latency = .zero; boxB.latency = .zero; boxA.erase()
            let hers = TripStore(storeKey: nil, snapshot: store.snapshot,
                                 sync: SyncCoordinator(transport: boxA),
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-cards"))
            let his = TripStore(storeKey: nil, snapshot: hers.snapshot,
                                sync: SyncCoordinator(transport: boxB),
                                ritual: SilentRitualScheduler(),
                                library: TripLibrary(key: "dithoi.library.checks-cards"))
            hers.role = .one
            his.role = .two

            let hospital = hers.addShowCard(native: "Xin đưa tôi đến bệnh viện",
                                            english: "Please take me to a hospital.",
                                            shortName: "hospital")
            await hers.syncNow()
            await his.syncNow()
            check("a card written on one phone reaches the other",
                  his.orderedShowCards.contains { $0.id == hospital.id })
            check("in the same order it was written in",
                  his.orderedShowCards.map(\.shortName) == hers.orderedShowCards.map(\.shortName),
                  "\(his.orderedShowCards.map(\.shortName))")

            // The language is a label, not a translation, and it is only ever
            // as good as the country somebody typed.
            check("Thailand speaks Thai", CountryFacts.lookup("Thailand")?.language == "Thai")
            check("Vietnam speaks Vietnamese", CountryFacts.lookup("Việt Nam")?.language == "Vietnamese")
            check("South Korea speaks Korean", CountryFacts.lookup("Korea")?.language == "Korean")
            check("the Netherlands still normalises", CountryFacts.lookup("the netherlands")?.language == "Dutch")
            // Rule 1, applied to a second column: a country with no single
            // honest answer says nothing rather than picking one of four.
            check("Belgium names no language", CountryFacts.lookup("Belgium")?.language == nil)
            check("and neither does India", CountryFacts.lookup("India")?.language == nil)

            // What the editor's first field is labelled, on the trip that ships.
            check("on day 12 the card editor asks for Thai", cards.currentLanguage == "Thai")
            let inVietnam = TripStore(storeKey: nil, snapshot: store.snapshot,
                                      ritual: SilentRitualScheduler(),
                                      library: TripLibrary(key: "dithoi.library.checks-cards"))
            inVietnam.setStart(Calendar.trip.date(byAdding: .day, value: -34, to: inVietnam.now) ?? inVietnam.start)
            check("and by day 35 it asks for Vietnamese", inVietnam.currentLanguage == "Vietnamese",
                  "\(inVietnam.currentCountry) -> \(inVietnam.currentLanguage ?? "nil")")
        }

        print("— a payload from the older build —")
        do {
            // Both collections are new on the wire. A phone that hasn't updated
            // pushes a payload without them, and "absent" has to mean "nothing
            // to say" — decoding it as `[]` would let one stale phone clear
            // every day plan and every card off the other on the next round.
            let encoded = (try? JSONEncoder().encode(store.payload)) ?? Data()
            if var json = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] {
                json.removeValue(forKey: "dayPlans")
                json.removeValue(forKey: "showCards")
                let stripped = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
                let old = try? JSONDecoder().decode(SyncPayload.self, from: stripped)
                check("a payload written before day plans still decodes", old != nil)

                // And the merge treats it as nothing said, not as an erasure.
                if let old {
                    let merged = SyncMerge.merge(local: store.payload, remote: old, as: .one).payload
                    check("and takes nothing away",
                          merged.dayPlans.count == store.dayPlans.count
                              && merged.showCards.count == store.showCards.count,
                          "\(merged.dayPlans.count) plans, \(merged.showCards.count) cards")
                }
            } else {
                check("the payload is a JSON object", false)
            }
        }

        print("— and counting —")
        do {
            // The trail's headline was the constant 1,840, printed under the
            // words "and counting" on the screen whose whole subject is
            // accumulated distance. The stamps have always carried coordinates.
            let travelled = store.kilometresTravelled
            print("     \(travelled) km along \(store.earnedStamps.count) of \(store.stamps.count) stamps")
            // The trail is eleven places, and a merge unions by id — so a second
            // store that seeded its own copy of the stamps instead of starting
            // from this trip's snapshot would silently give the trip two or
            // three of everything. It did, for two runs, and the only visible
            // symptom was a distance that stopped moving.
            check("the trail is still eleven places",
                  store.stamps.count == 11 &&
                  Set(store.stamps.map(\.code)).count == 11,
                  "got \(store.stamps.count): \(store.orderedStamps.map(\.code))")
            check("distance is counted, not written down", travelled > 0)
            check("and it is the right order of magnitude for northern Thailand",
                  (100...2_000).contains(travelled), "got \(travelled) km")

            // It has to move when the trail does — that is the whole claim.
            // On a copy, so this section leaves the shared store exactly as it
            // found it rather than quietly earning a stamp for everything after
            // it.
            let walking = TripStore(storeKey: nil, snapshot: store.snapshot,
                                    ritual: SilentRitualScheduler(),
                                    library: TripLibrary(key: "dithoi.library.checks-km"))
            let before = walking.kilometresTravelled
            if let next = walking.nextStamp {
                walking.arrive(at: next)
                check("earning a stamp moves it", walking.kilometresTravelled > before,
                      "\(before) -> \(walking.kilometresTravelled)")
            } else {
                check("there was a stamp left to earn", false)
            }
            check("and the trip it was copied from is untouched",
                  store.kilometresTravelled == before)

            // One place you have stood is not a distance travelled, and "0 km
            // and counting" would be a sentence assembled without reading the
            // number in it.
            let unstarted = TripStore(storeKey: nil,
                                      ritual: SilentRitualScheduler(),
                                      library: TripLibrary(key: "dithoi.library.checks-km"))
            check("nowhere yet is no distance", unstarted.kilometresTravelled == 0)

            let bangkok = CheckTrip.stamps(start: store.start)[0]
            let hanoi = CheckTrip.stamps(start: store.start).first { $0.city == "Hanoi" }
            check("Bangkok to Hanoi is about a thousand kilometres",
                  (900...1_100).contains(Int(bangkok.kilometres(to: hanoi ?? bangkok))),
                  "got \(Int(bangkok.kilometres(to: hanoi ?? bangkok)))")
            check("and a stamp is no distance from itself",
                  bangkok.kilometres(to: bangkok) < 0.001)
        }

        print("— what the app already knows about a day —")
        do {
            // The day page's footer: "฿4,180 · 14 km · 3 moments". Every figure
            // computed, every clause dropping when it has nothing to say.
            let copy = TripStore(storeKey: nil, snapshot: store.snapshot,
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-facts"))
            let first = copy.dayFacts(forDay: 1)
            let baht = copy.expenses(onDay: 1).reduce(0) { $0 + $1.amount }
            check("a baht day sums in baht", first.currency == .thb && baht > 0 && first.spent == baht,
                  "\(first.spent) of \(baht) \(String(describing: first.currency))")
            check("and is exact, with no ≈",
                  !first.converted && first.line?.hasPrefix(Currency.thb.format(baht)) == true,
                  first.line ?? "nil")

            // A card payment in euros on a baht day: the page says it converted.
            copy.add(Expense(date: CheckTrip.date(day: 1, hour: 22, start: copy.start),
                             amount: 20, currency: .eur, payer: .one, split: .evenly,
                             note: "Card", country: "Thailand"))
            let mixed = copy.dayFacts(forDay: 1)
            check("a euro line on a baht day makes it approximate",
                  mixed.converted && mixed.line?.hasPrefix("≈฿") == true, mixed.line ?? "nil")

            // A night in Thailand reads in baht whichever country today is in.
            check("a day's money is in that day's currency, not today's",
                  copy.dayFacts(forDay: 2).currency == copy.leg(forDay: 2)?.currency)

            // The kilometres are the trail's, shared out by day: the pages
            // add up to the headline, never to a second answer.
            let walked = copy.kilometresWalked
            check("the days' kilometres add up to the trail's",
                  walked.values.reduce(0, +) == copy.kilometresTravelled,
                  "\(walked.values.reduce(0, +)) of \(copy.kilometresTravelled)")
            if let next = copy.nextStamp {
                copy.arrive(at: next)
                check("and still do after another arrival",
                      copy.kilometresWalked.values.reduce(0, +) == copy.kilometresTravelled)
            }
            check("only the days somebody arrived on carry any",
                  walked.keys.allSatisfy { day in
                      copy.earnedStamps.contains { $0.earnedOn.map(copy.dayNumber(for:)) == day }
                  })

            // Each clause on its own, and nothing left over when all drop.
            check("a day with nothing in it has no line", DayFacts().line == nil)
            check("one moment agrees with its noun",
                  DayFacts(moments: 1).line == "1 moment", DayFacts(moments: 1).line ?? "nil")
            check("a quiet day drops the kilometres",
                  DayFacts(spent: 100, currency: .thb, moments: 2).line == "฿100 · 2 moments",
                  DayFacts(spent: 100, currency: .thb, moments: 2).line ?? "nil")
            check("and money with no currency is not money", DayFacts(spent: 100).line == nil)

            let blank = TripStore(storeKey: nil,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-facts"))
            check("a blank trip knows nothing about its first day",
                  blank.dayFacts(forDay: 1).line == nil)

            // The facts give way to the tags a clause at a time, money last.
            let full = DayFacts(spent: 1_240, currency: .thb, kilometres: 14, moments: 3)
            check("the line drops from the end, money last",
                  full.lines == ["฿1,240 · 14 km · 3 moments", "฿1,240 · 14 km", "฿1,240"],
                  full.lines.joined(separator: " / "))

            // In the page's own mono, at every size the page is drawn at: the
            // last thing the facts can shrink to leaves the tags most of the
            // line, and an ordinary day prints whole beside two tags.
            let worst = DayFacts(spent: 12_345_678, currency: .vnd, converted: true,
                                 kilometres: 2_745, moments: 12)
            for (where_, unit) in [("print", 612 / DayTextPage.side), ("phone", 190 / DayTextPage.side),
                                   ("small phone", 160 / DayTextPage.side)] {
                let size = CGFloat((9.5 * unit).rounded())
                func width(_ text: String, tracking: Double = DayFacts.tracking) -> Double {
                    let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular) as CTFont
                    let set = NSAttributedString(string: text.uppercased(), attributes: [
                        .font: font, .kern: size * CGFloat(tracking)
                    ])
                    let line = CTLineCreateWithAttributedString(set as CFAttributedString)
                    return Double(CTLineGetTypographicBounds(line, nil, nil, nil)) / unit
                }
                let shortest = worst.lines.last ?? ""
                check("the shortest facts leave the tags most of the line, \(where_)",
                      width(shortest) <= DayTextPage.width * 0.4,
                      "\(Int(width(shortest))) of \(Int(DayTextPage.width * 0.4)) · \(shortest)")
                // The printed page holds an ordinary day whole beside two
                // tags. A phone preview rounds its type up to whole points, so
                // there the same day may give up its last clause — the text
                // box's own scales differ between the two the same way — but
                // never more than that.
                let tags = width("Tired · proud", tracking: 0.14) + 8
                let kept = where_ == "print" ? full.lines[0] : full.lines[1]
                check("and an ordinary day keeps \(where_ == "print" ? "every clause" : "two clauses") beside two tags, \(where_)",
                      tags + width(kept) <= DayTextPage.width,
                      "\(Int(tags + width(kept))) of \(Int(DayTextPage.width))")
            }
        }

        print("— the blank line asks a question —")
        do {
            // Grey text in a field reads as an answer somebody gave. What makes
            // the night's placeholder safe is that it is always a question.
            let days = Array(1...store.dayCount)
            let all = days.flatMap { store.linePrompts(forDay: $0) }
            check("every prompt is a question", all.allSatisfy { $0.hasSuffix("?") },
                  all.first { !$0.hasSuffix("?") } ?? "")
            check("and fits the field", all.allSatisfy { $0.count <= LinePrompts.limit },
                  all.first { $0.count > LinePrompts.limit } ?? "")
            check("no day asks the same thing twice",
                  days.allSatisfy { Set(store.linePrompts(forDay: $0)).count == store.linePrompts(forDay: $0).count })

            // Only that day's: a missed night gets its own questions.
            let fromItsOwnDay = days.allSatisfy { day in
                var allowed = Set(LinePrompts.generic)
                for item in store.plan(forDay: day)?.items ?? [] {
                    if let prompt = LinePrompts.about(item.title) { allowed.insert(prompt) }
                }
                for stamp in store.earnedStamps where stamp.earnedOn.map(store.dayNumber(for:)) == day {
                    if let prompt = LinePrompts.about("Arriving in \(stamp.city)") { allowed.insert(prompt) }
                }
                for moment in store.moments(onDay: day) {
                    if let prompt = LinePrompts.after(moment.note) { allowed.insert(prompt) }
                }
                return Set(store.linePrompts(forDay: day)).isSubset(of: allowed)
            }
            check("each day asks only about itself", fromItsOwnDay)
            let planned = days.first { day in
                (store.plan(forDay: day)?.items ?? []).contains { LinePrompts.about($0.title) != nil }
            }
            check("a day with a plan asks about it",
                  planned.map { store.linePrompts(forDay: $0) != LinePrompts.generic } ?? false,
                  planned.map { store.linePrompts(forDay: $0).joined(separator: " / ") } ?? "no planned day")

            let blank = TripStore(storeKey: nil,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-prompts"))
            check("a blank trip asks the ordinary questions",
                  blank.linePrompts(forDay: 1) == LinePrompts.generic)
            check("a title's own punctuation doesn't double up",
                  LinePrompts.about("Night market?") == "Night market: how was it?",
                  LinePrompts.about("Night market?") ?? "nil")
            check("a name is set as typed",
                  LinePrompts.about("Wat Phra Singh") == "Wat Phra Singh: how was it?")
            check("and a note too long to ask about isn't asked",
                  LinePrompts.after(String(repeating: "a", count: 50)) == nil)
        }

        print("— the page bar scrubs by date —")
        do {
            let nights = store.bookNights
            let days = Array(1...store.dayCount)
            let landed = days.compactMap { store.bookSpreadIndex(forDay: $0) }
            check("the book has nights to scrub to", !nights.isEmpty, "\(nights.count)")
            check("every day of the trip lands somewhere",
                  landed.count == days.count && landed.allSatisfy(store.bookPlan.spreads.indices.contains))
            check("and always on a night, never on a title or a map",
                  landed.allSatisfy { store.bookDay(ofSpreadAt: $0) != nil })
            check("a written night lands on its own spread",
                  nights.allSatisfy { store.bookSpreadIndex(forDay: $0.day) == $0.index })
            check("later in the trip is never earlier in the book",
                  zip(landed, landed.dropFirst()).allSatisfy { $0 <= $1 })
            if let missed = days.first(where: { day in !nights.contains { $0.day == day } }) {
                check("a missed night says so", store.scrubLabel(forDay: missed).hasSuffix("no page"),
                      store.scrubLabel(forDay: missed))
            }
            if let written = nights.first {
                check("and a written one says where it is",
                      store.scrubLabel(forDay: written.day).contains("p. \(store.bookPage(forDay: written.day) ?? -1)"),
                      store.scrubLabel(forDay: written.day))
            }
            let blank = TripStore(storeKey: nil,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-scrub"))
            check("an empty book has nowhere to scrub to", blank.bookSpreadIndex(forDay: 1) == nil)
            check("and a blank trip's label leaves the place out, not a dash",
                  !blank.scrubLabel(forDay: 1).contains(TripStore.unknownPlace),
                  blank.scrubLabel(forDay: 1))
        }

        print("— a postcard of the week, offered and never stored —")
        do {
            let writing = TripStore(storeKey: nil, snapshot: store.snapshot,
                                    ritual: SilentRitualScheduler(),
                                    library: TripLibrary(key: "dithoi.library.checks-postcard"))
            func page(_ day: Int) -> JournalEntry {
                JournalEntry(dayNumber: day, date: writing.date(forDay: day), city: writing.city(forDay: day),
                             line: "Day \(day)", tags: [], hasPhoto: false, author: writing.role)
            }
            let tonight = writing.dayNumber
            writing.journal = []
            let before = (1...writing.dayCount).filter { $0 != writing.dayNumber }
            for day in before.prefix(6) { writing.save(entry: page(day)) }
            check("six nights are not a week", writing.postcardOffer(after: page(before[5])) == nil)
            writing.save(entry: page(tonight))
            check("the seventh, written tonight, offers its week",
                  writing.postcardOffer(after: page(tonight)) == writing.postcardWeek(forDay: tonight),
                  "\(String(describing: writing.postcardOffer(after: page(tonight))))")
            // `tonight` is whatever day the shared store's clock has reached
            // by here, so the other nights are picked around it.
            let others = (1...writing.dayCount).filter { $0 != tonight }
            let eighth = others.first { day in !writing.myEntries.contains { $0.dayNumber == day } } ?? 1
            writing.save(entry: page(eighth))
            check("and the eighth does not", writing.postcardOffer(after: page(eighth)) == nil,
                  "\(writing.nightsWritten) nights")

            // Catching up is not an occasion.
            writing.journal = []
            for day in others.prefix(7) { writing.save(entry: page(day)) }
            check("a seventh night written late is not offered",
                  writing.nightsWritten == 7 && writing.postcardOffer(after: page(others[6])) == nil)

            let weeks = writing.postcardWeeks
            check("every week offered has a page in it",
                  !weeks.isEmpty && weeks.allSatisfy { !writing.postcardSpreads(week: $0).isEmpty })
            check("and only that week's pages",
                  weeks.allSatisfy { week in
                      writing.postcardSpreads(week: week).allSatisfy {
                          writing.bookDay(ofSpreadAt: $0).map(writing.postcardDays(week: week).contains) ?? false
                      }
                  })
            let otherSlot = writing.role.other
            check("and only this phone's",
                  weeks.allSatisfy { week in
                      writing.postcardSpreads(week: week).allSatisfy { index in
                          guard case .day(let id) = writing.bookPlan.spreads[index] else { return false }
                          return writing.entry(id)?.author != otherSlot
                      }
                  })
            check("the last week stops at the last day",
                  writing.postcardDays(week: writing.postcardWeek(forDay: writing.dayCount)).upperBound
                      == writing.dayCount)
            let routes = (1...writing.postcardWeek(forDay: writing.dayCount)).map(writing.postcardRoute(week:))
            check("a route names each place once", routes.allSatisfy { Set($0).count == $0.count })
            check("and the week's seal was earned that week",
                  (1...writing.postcardWeek(forDay: writing.dayCount)).allSatisfy { week in
                      writing.postcardStamp(week: week).flatMap(\.earnedOn)
                          .map { writing.postcardDays(week: week).contains(writing.dayNumber(for: $0)) } ?? true
                  })

            // Never the observer, never a closed trip.
            writing.journal = []
            for day in before.prefix(6) { writing.save(entry: page(day)) }
            writing.save(entry: page(tonight))
            let travellerSees = writing.postcardOffer(after: page(tonight)) != nil
            let holder = writing.participant
            writing.participant = .writer
            check("the observer is never offered one",
                  travellerSees && writing.postcardOffer(after: page(tonight)) == nil)
            writing.participant = holder
            writing.closeTrip()
            check("nor is a closed trip", writing.postcardOffer(after: page(tonight)) == nil)
        }

        print("— moving the clock, not the trip —")
        do {
            // Every one of these used to be untestable. `now` was `Date()`, so
            // the only lever was moving the trip's start date around today —
            // which can't reach the last day, midnight, or another timezone.
            // One frozen trip, many moments. Seeding derives the departure date
            // from the clock, so a store built at a later moment would simply
            // be a later trip that still opens on day 12 — the trip has to hold
            // still for moving the clock to mean anything.
            let frozen = store.snapshot
            let departure = frozen.start

            func phone(at moment: Date) -> TripStore {
                TripStore(storeKey: nil, snapshot: frozen, clock: { moment },
                          sync: SyncCoordinator(transport: {
                              let b = LoopbackSyncTransport(named: "checks-clock")
                              b.latency = .zero; return b
                          }()),
                          ritual: SilentRitualScheduler(),
                          library: TripLibrary(key: "dithoi.library.checks-clock"))
            }

            func day(_ n: Int) -> Date {
                Calendar.trip.date(byAdding: DateComponents(day: n - 1, hour: 12),
                                   to: departure) ?? departure
            }

            let midTrip = phone(at: day(12))
            check("the clock decides which day it is", midTrip.dayNumber == 12,
                  "got \(midTrip.dayNumber)")
            check("and it isn't the last one", !midTrip.isFinalDay)

            let lastDay = phone(at: day(61))
            check("the last day is reachable at all", lastDay.dayNumber == 61 && lastDay.isFinalDay,
                  "day \(lastDay.dayNumber)")

            // One minute either side of midnight, which no amount of moving the
            // start date could ever have expressed.
            let eve = Calendar.trip.date(byAdding: DateComponents(day: 11, hour: 23, minute: 59),
                                         to: departure)!
            let past = Calendar.trip.date(byAdding: DateComponents(day: 12, minute: 1),
                                          to: departure)!
            check("midnight rolls the day over",
                  phone(at: eve).dayNumber == 12 && phone(at: past).dayNumber == 13,
                  "\(phone(at: eve).dayNumber) then \(phone(at: past).dayNumber)")

            // J10 · "the one that never opened" is only a fact once the trip is
            // over, and until the clock could be moved there was no way to get
            // a store into that state at all.
            let afterwards = phone(at: Calendar.trip.date(byAdding: .day, value: 70, to: departure)!)
            check("and the trip can be over", afterwards.phase.isAfter)
            check("only then does a letter count as never delivered",
                  midTrip.undeliveredLetters.isEmpty && !afterwards.undeliveredLetters.isEmpty,
                  "\(midTrip.undeliveredLetters.count) mid-trip, \(afterwards.undeliveredLetters.count) after")
        }

        print("— the ending comes up once, and keeps its promise —")
        do {
            // `isFinalDay` stays true from the last day on, because `dayNumber`
            // clamps, and nothing recorded that the ending had been shown: it
            // came up on every launch until the trip was closed. And its "it
            // stops asking for a page today" was undone the moment the app went
            // quiet, because `rescheduleRitual()` armed tonight's prompt again.
            let fixture = CheckTrip.snapshot()
            func phone(_ snapshot: TripSnapshot, onDay n: Int,
                       ritual: SilentRitualScheduler? = nil) -> TripStore {
                let moment = Calendar.trip.date(byAdding: DateComponents(day: n - 1, hour: 12),
                                                to: snapshot.start) ?? snapshot.start
                return TripStore(storeKey: nil, snapshot: snapshot, clock: { moment },
                                 ritual: ritual ?? SilentRitualScheduler())
            }

            let ritual = SilentRitualScheduler()
            let last = phone(fixture, onDay: fixture.dayCount, ritual: ritual)
            check("the last day puts the ending up", last.endingDue)
            last.rescheduleRitual()
            let promptedBefore = !ritual.scheduled.isEmpty
            last.noteEndingShown()
            check("showing it records it", !last.endingDue && last.endingShown)
            check("and cancels the prompt", ritual.scheduled.isEmpty)
            last.rescheduleRitual()
            check("which going quiet no longer re-arms",
                  ritual.scheduled.isEmpty, "was prompted before: \(promptedBefore)")

            let relaunched = phone(last.snapshot, onDay: fixture.dayCount)
            check("a relaunch on the last day doesn't show it again", !relaunched.endingDue)
            let dayAfter = phone(last.snapshot, onDay: fixture.dayCount + 3)
            check("nor does any day after it", dayAfter.isFinalDay && !dayAfter.endingDue)

            let midTrip = phone(fixture, onDay: 12)
            midTrip.noteEndingShown()
            check("it can't be marked shown before the trip gets there",
                  midTrip.endingShownForDays == nil && !midTrip.endingDue)

            let longer = phone(last.snapshot, onDay: fixture.dayCount)
            longer.setDayCount(fixture.dayCount + 7)
            check("a longer trip isn't over on the old last day", !longer.endingDue && !longer.endingShown)
            let newLast = phone(longer.snapshot, onDay: fixture.dayCount + 7)
            check("and gets the ending once more on its new one", newLast.endingDue)

            var withRecord = last.snapshot
            withRecord.endingShownForDays = fixture.dayCount
            if let data = try? JSONEncoder().encode(withRecord),
               var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                check("the record is on the snapshot", json["endingShownForDays"] as? Int == fixture.dayCount)
                json.removeValue(forKey: "endingShownForDays")
                let stripped = (try? JSONSerialization.data(withJSONObject: json)).flatMap(TripSnapshot.decode)
                check("and a file from before it opens without it",
                      stripped != nil && stripped?.endingShownForDays == nil)
            } else {
                check("the snapshot encodes", false)
            }

            check("the ending says how long the trip was",
                  Formatting.tripLength(days: 61) == "two months", Formatting.tripLength(days: 61))
            let lengths = [1: "a day", 10: "ten days", 13: "thirteen days", 14: "two weeks",
                           21: "three weeks", 55: "eight weeks", 56: "two months", 30: "four weeks",
                           365: "twelve months", 548: "eighteen months", 730: "two years", 0: "a day"]
            let wrong = lengths.filter { Formatting.tripLength(days: $0.key) != $0.value }
                .map { "\($0.key): \(Formatting.tripLength(days: $0.key))" }
            check("in days, weeks, months or years", wrong.isEmpty, wrong.joined(separator: ", "))
        }

        print("— a letter is signed by whoever wrote it —")
        do {
            let home = TripStore(storeKey: nil, ritual: SilentRitualScheduler())
            home.participant = .writer
            home.writeTo(.one)
            let unnamed = home.startLetter(title: "", condition: .nextOnline)
            // Not "— Home", which is what `observerName` falls back to.
            check("with no name given, a letter starts unsigned", unnamed.signature.isEmpty,
                  unnamed.signature)
            home.renameObserver(to: "  Linh ")
            let named = home.startLetter(title: "", condition: .nextOnline)
            check("with one, it's signed with it", named.signature == "— Linh", named.signature)
            var old = named
            old.signature = TripStore.legacySignature
            check("a draft holding the design's sign-off takes the observer's",
                  home.signature(forDraft: old) == "— Linh")
            old.signature = "— your mother"
            check("one they signed keeps what they wrote",
                  home.signature(forDraft: old) == "— your mother")
        }

        print("— a drop is sealed to the phone it is addressed to —")
        do {
            // The record name carries the recipient, and the old comment on
            // `CloudKitLetterDropTransport` called that the lock. It isn't:
            // both travellers are participants in the same shared zone and both
            // know `tripID` — it is on the payload — so the name is derivable,
            // and the zone's *owner* can read every record in their own zone
            // regardless. The addressing stops the wrong phone from learning a
            // box exists. This is what stops it reading one.
            let tripID = UUID()
            let hers = LetterKeyStore(account: "checks-seal-hers-\(UUID().uuidString)")
            let his = LetterKeyStore(account: "checks-seal-his-\(UUID().uuidString)")
            defer { hers.discard(); his.discard() }

            let sealed = SealedLetter(
                Letter(number: 1, title: "For you", writtenOn: Date(),
                       condition: .nextOnline, hint: "soon",
                       paragraphs: ["Something only she should read."],
                       signature: "— me", sealedAt: Date()),
                sealedAt: Date())
            let drop = LetterDrop(tripID: tripID, recipient: .one,
                                  letters: [sealed], updatedAt: Date())

            let ciphertext = try? LetterSeal.seal(drop, to: .one, using: hers.publicKey)
            check("a drop seals", ciphertext != nil)

            // The letter's words must not be sitting in the bytes. This is the
            // whole claim, so it is checked against the bytes rather than
            // against the API.
            if let ciphertext {
                let plain = Data("Something only she should read.".utf8)
                check("and the words are not in what goes over the wire",
                      ciphertext.range(of: plain) == nil)
            }

            let opened = ciphertext.flatMap {
                try? LetterSeal.open($0, as: .one, tripID: tripID,
                                     with: try hers.privateKey())
            }
            check("the addressed phone opens it", opened?.letters.count == 1)
            check("with the letter intact",
                  opened?.letters.first?.paragraphs == sealed.paragraphs)

            // The other traveller is a participant in the same zone. Holding the
            // ciphertext is exactly the position they are in.
            var otherOpened: LetterDrop?
            if let ciphertext {
                otherOpened = try? LetterSeal.open(ciphertext, as: .one, tripID: tripID,
                                                   with: try his.privateKey())
            }
            check("the other traveller's key opens nothing", otherOpened == nil)

            // Bound to the trip and the slot, so a drop cannot be replayed into
            // another trip or read as the other slot's post even by the phone
            // that legitimately holds the key.
            var wrongSlot: LetterDrop?
            var wrongTrip: LetterDrop?
            if let ciphertext {
                wrongSlot = try? LetterSeal.open(ciphertext, as: .two, tripID: tripID,
                                                 with: try hers.privateKey())
                wrongTrip = try? LetterSeal.open(ciphertext, as: .one, tripID: UUID(),
                                                 with: try hers.privateKey())
            }
            check("and it cannot be read as the other slot's post", wrongSlot == nil)
            check("nor replayed into another trip", wrongTrip == nil)

            // Two seals of the same drop must differ — an ephemeral key per
            // seal, so identical post doesn't produce identical bytes anybody
            // watching the zone could match against.
            let again = try? LetterSeal.seal(drop, to: .one, using: hers.publicKey)
            check("two seals of one drop are not the same bytes",
                  ciphertext != nil && again != nil && ciphertext != again)

            // A recipient who hasn't synced yet has published no key. Posting in
            // clear then would be the failure this whole change exists to stop,
            // so it has to be refused and named.
            var refusal: LetterSeal.Failure?
            do { _ = try LetterSeal.seal(drop, to: .one, using: nil) }
            catch { refusal = error as? LetterSeal.Failure }
            check("a drop with nowhere sealed to go is refused, not sent in clear",
                  refusal == .noRecipientKey, "\(String(describing: refusal))")

            // And the private half is not in anything that leaves the phone. The
            // payload's own list is pinned whole, further down.
            let ring = Mirror(reflecting: LetterKeyring.blank).children.compactMap(\.label)
            check("the keyring that travels is one public key per slot",
                  ring.sorted() == ["one", "two"], "\(ring)")
        }

        print("— the private half is not in the preferences —")
        do {
            // The whole trip used to be JSON in `UserDefaults.standard`: the
            // journal, every letter's full text, the moments, the ledger — and
            // through the shelf, every archived trip as well. That is the app's
            // preferences plist. It is in every iCloud and Finder backup, it is
            // plaintext, and it carries the default protection class, so it is
            // readable whenever the phone has been unlocked once since boot.
            //
            // Meanwhile the passport scans got AES-GCM and a backup exclusion.
            // `Review.md` §2.3 named the asymmetry and only the photograph half
            // was ever fixed. This is the other half.
            let key = "dithoi.trip.checks-protected"
            let shelfKey = "dithoi.library.checks-protected"
            Storage.forget(key)
            Storage.forget(shelfKey)

            // Day 40, so day 20's page is one that has happened: the store
            // refuses a page for a night still to come.
            let protectedTrip = CheckTrip.snapshot()
            let phone = TripStore(storeKey: key,
                                  snapshot: protectedTrip,
                                  clock: { Calendar.trip.date(byAdding: .day, value: 39,
                                                              to: protectedTrip.start)! },
                                  sync: SyncCoordinator(transport: {
                                      let box = LoopbackSyncTransport(named: "checks-protected")
                                      box.erase()
                                      return box
                                  }()),
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: shelfKey))
            phone.save(entry: JournalEntry(dayNumber: 20, date: phone.now, city: "Hội An",
                                           line: "Something nobody else gets to read",
                                           tags: [], hasPhoto: false, author: phone.role))
            // Awaited: the write is deliberately off the main actor, so a
            // synchronous `flush()` here would be read before the bytes landed.
            await phone.flushAndWait()

            check("nothing about the trip is left in the preferences",
                  Storage.defaults.data(forKey: key) == nil)
            check("and the file has it instead",
                  ((try? Storage.readProtected(named: key)) ?? nil) != nil)

            // The point of the file is that another store reads the same trip.
            // Losing that would be trading a privacy problem for a data-loss
            // one, which is the trade `PhotoStore` already made once by mistake.
            let reopened = TripSnapshot.stored(key: key)
            var reread: TripSnapshot?
            if case .trip(let s) = reopened { reread = s }
            check("and a second store reads the same trip back",
                  reread?.tripID == phone.tripID)
            check("with the page that was written to it",
                  reread?.journal.contains { $0.line.contains("nobody else gets to read") } == true)

            // The shelf is the larger half: a phone two trips in holds more
            // private text in closed books than in the live one.
            phone.closeTrip()
            check("a closed trip goes to the file too",
                  ((try? Storage.readProtected(named: shelfKey)) ?? nil) != nil)
            check("and not to the preferences",
                  Storage.defaults.data(forKey: shelfKey) == nil)

            Storage.forget(key)
            Storage.forget(shelfKey)
        }

        print("— a trip written by the old build moves across —")
        do {
            // An install that already ran the `UserDefaults` build has its trip
            // in the plist and nothing in the file. It must arrive intact, and
            // the old copy must not be removed until the new one has been read
            // back — a remove on faith loses the trip whenever the write failed,
            // and the write can now fail, because a protected file is refused
            // while the phone is locked.
            let key = "dithoi.trip.checks-migration"
            Storage.forget(key)

            let legacy = (try? JSONEncoder().encode(CheckTrip.snapshot())) ?? Data()
            Storage.defaults.set(legacy, forKey: key)
            check("the old build's trip is in the preferences to start with",
                  Storage.defaults.data(forKey: key) == legacy)

            let found = TripSnapshot.stored(key: key)
            var moved: TripSnapshot?
            if case .trip(let s) = found { moved = s }
            check("it opens", moved?.tripID == CheckTrip.defaultTripID)
            check("its journal came with it", moved?.journal.isEmpty == false)
            check("its letters came with it", moved?.letters.isEmpty == false)
            check("the file now holds it byte for byte",
                  ((try? Storage.readProtected(named: key)) ?? nil) == legacy)
            check("and only then is the preferences copy gone",
                  Storage.defaults.data(forKey: key) == nil)

            // Running again is a no-op rather than a second migration over the
            // top of whatever has been written since.
            let after = TripSnapshot.stored(key: key)
            var again: TripSnapshot?
            if case .trip(let s) = after { again = s }
            check("a second launch migrates nothing and loses nothing",
                  again?.tripID == CheckTrip.defaultTripID)

            // A trip at both addresses keeps the file. The file is what the app
            // writes now, so it is by definition the newer of the two.
            Storage.defaults.set(Data("older".utf8), forKey: key)
            _ = TripSnapshot.stored(key: key)
            check("a stale preferences copy never wins over the file",
                  ((try? Storage.readProtected(named: key)) ?? nil) == legacy
                  && Storage.defaults.data(forKey: key) == nil)

            Storage.forget(key)
        }

        print("— a saved trip is never written over —")
        do {
            let key = "dithoi.trip.checks-fault"

            // Field by field with defaults, which is what the type has always
            // claimed. Strip each key in turn: every one of them has to survive,
            // because a throw here isn't a missing field, it's a lost trip —
            // `load` swallows it and the store re-seeds the sample over the top.
            let encoded = (try? JSONEncoder().encode(store.snapshot)) ?? Data()
            if let json = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] {
                var lost: [String] = []
                for field in json.keys {
                    var stripped = json
                    stripped.removeValue(forKey: field)
                    let data = (try? JSONSerialization.data(withJSONObject: stripped)) ?? Data()
                    if TripSnapshot.decode(data) == nil { lost.append(field) }
                }
                check("a snapshot missing any one field still opens", lost.isEmpty,
                      lost.isEmpty ? "\(json.count) fields" : "lost on: \(lost.joined(separator: ", "))")
            } else {
                check("the snapshot is a JSON object", false)
            }

            // And the part no default can rescue: bytes that aren't a trip at
            // all. "Nothing saved" and "saved and unreadable" used to be the
            // same answer — `nil` — and both re-seeded.
            try? Storage.writeProtected(Data("not a trip".utf8), named: key)
            check("unreadable is not the same as absent",
                  { if case .unreadable = TripSnapshot.stored(key: key) { return true }; return false }())
            check("and absent is still absent",
                  { if case .none = TripSnapshot.stored(key: "dithoi.trip.nothing-here") { return true }
                    return false }())

            let faulted = TripStore(storeKey: key,
                                    sync: SyncCoordinator(transport: LoopbackSyncTransport(named: "checks-fault")),
                                    ritual: SilentRitualScheduler(),
                                    library: TripLibrary(key: "dithoi.library.checks-fault"))
            check("a store that met one says so", faulted.storageFault)
            faulted.tripName = "Scribbled over the top"
            // Awaited. The save is debounced, so read straight back the bytes
            // were always still there and this could not fail.
            let wrote = await faulted.flushAndWait()
            check("and refuses to write, so the bytes survive",
                  !wrote && ((try? Storage.readProtected(named: key)) ?? nil) == Data("not a trip".utf8),
                  "the unreadable trip was overwritten")
            Storage.forget(key)
        }

        print("— what a trip that won't open leaves alone —")
        do {
            // Refusing to write was only half of it. The prune runs on every
            // foreground, and a trip that wouldn't open names no photographs
            // and no documents, so every file it owned looked like an orphan:
            // the JSON survived and everything it pointed at was deleted.
            let key = "dithoi.trip.checks-fault-files"
            let shelfKey = "dithoi.library.checks-fault-files"
            Storage.forget(key)
            Storage.forget(shelfKey)

            /// Raw files, not through the vault's seal: these are about names
            /// on disk, and the seal wants this Mac's Keychain.
            func putPhoto(_ id: String) {
                try? Data("jpeg".utf8).write(
                    to: Storage.directory("Photos").appendingPathComponent("\(id).jpg"))
            }
            let passport = UUID()
            func putScan() {
                try? Data("sealed".utf8).write(
                    to: Storage.directory("Documents").appendingPathComponent("\(passport.uuidString)-000.scan"))
            }
            func open(_ key: String?, library: TripLibrary) -> TripStore {
                TripStore(storeKey: key,
                          sync: SyncCoordinator(transport: LoopbackSyncTransport(named: "checks-fault-files")),
                          ritual: SilentRitualScheduler(), library: library)
            }
            let junk = Data("not a trip".utf8)

            putPhoto("fault-page")
            putScan()
            try? Storage.writeProtected(junk, named: key)
            let faulted = open(key, library: TripLibrary(key: shelfKey))
            check("the trip is there and won't open", faulted.storageFault)
            check("the wake-up prune takes none of its photographs",
                  faulted.pruneOrphanedPhotos() == 0 && PhotoStore.shared.exists("fault-page"))
            check("nor its scans",
                  faulted.pruneOrphanedScans() == 0 && ScanVault.shared.pageCount(for: passport) == 1)
            faulted.beginNextTrip(discarding: true)
            faulted.resetTrip()
            check("nor does throwing away the blank one drawn in its place",
                  PhotoStore.shared.exists("fault-page") && ScanVault.shared.pageCount(for: passport) == 1)
            check("and somebody is told, with what is safe said first",
                  faulted.storageNotice?.message.hasPrefix("It's still on this phone") == true)

            // The same files on a trip that opened, so the guard is known to be
            // the fault and not a prune that never runs.
            Storage.forget(key)
            let healthy = open(key, library: TripLibrary(key: shelfKey))
            check("a phone with nothing saved has no fault to report",
                  !healthy.storageFault && healthy.storageNotice == nil)
            healthy.pruneOrphanedPhotos()
            healthy.pruneOrphanedScans()
            check("and there the same files are orphans, and go",
                  !PhotoStore.shared.exists("fault-page") && ScanVault.shared.pageCount(for: passport) == 0)
            Storage.forget(key)
        }

        print("— a shelf that won't open isn't an empty one —")
        do {
            let key = "dithoi.library.checks-shelf-fault"
            Storage.forget(key)
            Storage.forget(key + ".plan")
            let junk = Data("not a shelf".utf8)

            func putPhoto(_ id: String) {
                try? Data("jpeg".utf8).write(
                    to: Storage.directory("Photos").appendingPathComponent("\(id).jpg"))
            }
            func phone(_ library: TripLibrary) -> TripStore {
                var trip = CheckTrip.snapshot()
                trip.tripID = UUID()
                trip.documents = []
                let store = TripStore(storeKey: "dithoi.trip.checks-shelf-fault", snapshot: trip,
                                      sync: SyncCoordinator(transport: LoopbackSyncTransport(named: "checks-shelf-fault")),
                                      ritual: SilentRitualScheduler(), library: library)
                store.hasOpened = true
                return store
            }
            /// What is in `Store/` under this shelf's name, beside the shelf.
            func aside() -> [Data] {
                let folder = Storage.directory("Store")
                let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                return names.filter { $0.hasPrefix(key + ".unreadable-") }
                    .compactMap { try? Data(contentsOf: folder.appendingPathComponent($0)) }
            }

            check("no shelf yet is not a fault", !TripLibrary(key: key).storageFault)

            try? Storage.writeProtected(junk, named: key)
            putPhoto("shelf-page")
            let library = TripLibrary(key: key)
            let live = phone(library)
            check("a shelf that won't open says so",
                  library.storageFault && live.storageNotice?.title.contains("finished trips") == true)
            check("and the prune leaves its books' photographs",
                  live.pruneOrphanedPhotos() == 0 && PhotoStore.shared.exists("shelf-page"))

            let closing = live.tripID
            live.closeTrip()
            let relaunched = TripLibrary(key: key)
            check("closing a trip still shelves it", relaunched.shelf.map(\.id) == [closing],
                  "\(relaunched.shelf.count) on the shelf")
            check("and the shelf that wouldn't open is kept, not written over", aside() == [junk],
                  "\(aside().count) set aside")
            check("its photographs outlive the relaunch too",
                  phone(relaunched).pruneOrphanedPhotos() == 0 && PhotoStore.shared.exists("shelf-page"))
            check("with nothing left to warn about", phone(relaunched).storageNotice == nil)

            // A second bad day doesn't cost the first one's file.
            let worse = Data("nor is this".utf8)
            try? Storage.writeProtected(worse, named: key)
            phone(TripLibrary(key: key)).closeTrip()
            check("a second one is kept beside the first", Set(aside()) == [junk, worse])

            Storage.forget(key)
            check("a reset takes what was set aside with it", aside().isEmpty)
            phone(TripLibrary(key: key)).pruneOrphanedPhotos()
            check("and only then are those photographs orphans", !PhotoStore.shared.exists("shelf-page"))

            // Locked at launch, open by the time a trip is closed.
            let shelved = phone(TripLibrary(key: key))
            shelved.closeTrip()
            let real = ((try? Storage.readProtected(named: key)) ?? nil) ?? Data()
            try? Storage.writeProtected(junk, named: key)
            let locked = TripLibrary(key: key)
            check("a shelf locked at launch reads as a fault", locked.storageFault)
            try? Storage.writeProtected(real, named: key)
            let second = phone(locked)
            second.closeTrip()
            check("and is read again before a trip joins it",
                  Set(TripLibrary(key: key).shelf.map(\.id)) == [shelved.tripID, second.tripID]
                      && aside().isEmpty && !locked.storageFault)

            // One book rather than the whole shelf.
            Storage.forget(key)
            putPhoto("shelf-page")
            let oneBad = TripLibrary(key: key)
            oneBad.archive(live.summary, snapshot: junk)
            check("one book that won't open keeps the photographs as well",
                  phone(oneBad).pruneOrphanedPhotos() == 0 && PhotoStore.shared.exists("shelf-page"))

            // The plan has a file of its own and had the same answer.
            Storage.forget(key)
            Storage.forget(key + ".plan")
            try? Storage.writeProtected(junk, named: key + ".plan")
            let planner = TripLibrary(key: key)
            check("a plan that won't open can still be started again",
                  phone(planner).makePlan() != nil && TripLibrary(key: key).plan != nil)
            check("and the old one is kept", Storage.hasSetAside(named: key + ".plan"))

            planner.erase()
            check("erasing the shelf leaves nothing under its name",
                  !Storage.hasSetAside(named: key) && !Storage.hasSetAside(named: key + ".plan")
                      && ((try? Storage.readProtected(named: key + ".plan")) ?? nil) == nil)
            Storage.forget("dithoi.trip.checks-shelf-fault")
            PhotoStore.shared.eraseAll()
        }

        print("— a flight doesn't move the trip —")
        do {
            // The start used to be saved as an instant: midnight where it was
            // picked. One April in Amsterdam is still the thirty-first of March
            // in New York, so flying west put every day one ahead.
            let settled = ProcessInfo.processInfo.environment["TZ"]
            /// The phone lands. `TZ` and a reset is what macOS reads for "the
            /// system zone changed", which is what iOS does on arrival.
            func land(in zone: String?) {
                if let zone { setenv("TZ", zone, 1) } else { unsetenv("TZ") }
                NSTimeZone.resetSystemTimeZone()
            }
            func here(_ month: Int, _ day: Int, _ hour: Int = 12, year: Int = 2027) -> Date {
                Calendar.trip.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
            }
            let around = ["Pacific/Honolulu", "America/Los_Angeles", "America/New_York", "Europe/London",
                          "Europe/Amsterdam", "Asia/Kathmandu", "Asia/Bangkok", "Asia/Seoul",
                          "Pacific/Auckland"]

            land(in: "Europe/Amsterdam")
            check("the app's calendar is where the phone is",
                  Calendar.trip.timeZone.identifier == "Europe/Amsterdam", Calendar.trip.timeZone.identifier)
            var trip = CheckTrip.snapshot()
            trip.start = here(4, 1)
            var clock = here(4, 5)
            let library = TripLibrary(key: "dithoi.library.checks-zones")
            let phone = TripStore(storeKey: nil, snapshot: trip, clock: { clock },
                                  ritual: SilentRitualScheduler(), library: library)
            check("day 5 at home", phone.dayNumber == 5 && phone.start.text("d MMM") == "1 Apr")
            let saved = (try? JSONEncoder().encode(phone.snapshot)) ?? Data()
            let summary = (try? JSONEncoder().encode(phone.summary)) ?? Data()

            var wrong: [String] = []
            // Kiritimati is +14 and Pago Pago −11: the same hour, a day apart.
            for zone in around + ["Pacific/Kiritimati", "Pacific/Pago_Pago"] {
                land(in: zone)
                clock = here(4, 5)
                // Still running, and opened afresh.
                let reopened = TripSnapshot.decode(saved).map {
                    TripStore(storeKey: nil, snapshot: $0, clock: { clock },
                              ritual: SilentRitualScheduler(), library: library)
                }
                for (how, store) in [("running", phone), ("reopened", reopened ?? phone)] {
                    let said = "day \(store.dayNumber), from \(store.start.text("d MMM"))"
                    if said != "day 5, from 1 Apr" { wrong.append("\(how) in \(zone): \(said)") }
                }
                // Asked at both ends of the day, so the day turns at midnight
                // here and not at midnight in the last city.
                if phone.dayNumber(for: here(4, 5, 0)) != 5 || phone.dayNumber(for: here(4, 5, 23)) != 5 {
                    wrong.append("the day turns at the wrong midnight in \(zone)")
                }
                let spine = try? JSONDecoder().decode(TripSummary.self, from: summary)
                if spine?.start.text("d MMM") != "1 Apr" { wrong.append("the shelf in \(zone)") }
            }
            check("still day 5, and still from 1 April, in every zone", wrong.isEmpty,
                  wrong.prefix(4).joined(separator: "; "))

            // The app saves wherever it is, so the file makes the trip too:
            // written again at every stop, and read at the next.
            var carried = saved
            wrong = []
            for zone in ["Pacific/Kiritimati", "Pacific/Pago_Pago", "Pacific/Chatham"] + around {
                land(in: zone)
                guard let opened = TripSnapshot.decode(carried) else { wrong.append(zone); break }
                if opened.start.text("d MMM") != "1 Apr" { wrong.append("\(zone): \(opened.start.text("d MMM"))") }
                carried = (try? JSONEncoder().encode(opened)) ?? Data()
            }
            check("and a file saved again at every stop doesn't drift", wrong.isEmpty,
                  wrong.joined(separator: "; "))

            // A file from the build before: midnight as an instant, with no
            // word about whose. Both seasons, because the offsets move.
            wrong = []
            for (month, day, expected) in [(4, 1, "1 Apr"), (1, 10, "10 Jan"), (7, 31, "31 Jul")] {
                for written in around {
                    land(in: written)
                    let instant = here(month, day, 0).timeIntervalSinceReferenceDate
                    var json = (try? JSONSerialization.jsonObject(with: saved)) as? [String: Any] ?? [:]
                    json["start"] = instant
                    let old = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
                    for read in around {
                        land(in: read)
                        let got = TripSnapshot.decode(old)?.start.text("d MMM") ?? "nothing"
                        if got != expected { wrong.append("\(written) read in \(read): \(got)") }
                    }
                }
            }
            check("a trip saved by the build before opens on its own day, anywhere", wrong.isEmpty,
                  wrong.prefix(4).joined(separator: "; "))

            // Two phones, two zones, one start. Read as instants the two
            // midnights were a day apart, and the merge moved the whole ledger
            // to close a gap that wasn't there.
            land(in: "Asia/Bangkok")
            var away = phone.payload
            away.settings.updatedAt = Date(timeIntervalSinceReferenceDate: 900_000_000)
            let sent = (try? JSONEncoder().encode(away)) ?? Data()
            land(in: "Europe/Amsterdam")
            if let remote = try? JSONDecoder().decode(SyncPayload.self, from: sent) {
                let merged = SyncMerge.merge(local: phone.payload, remote: remote, as: .one).payload
                check("the two agree on the start", merged.settings.start.text("d MMM") == "1 Apr")
                check("and the merge moves nobody's spending",
                      !merged.expenses.isEmpty
                          && Dictionary(uniqueKeysWithValues: merged.expenses.map { ($0.id, $0.date) })
                              == Dictionary(uniqueKeysWithValues: phone.expenses.map { ($0.id, $0.date) }))
            } else {
                check("the other phone's payload decodes", false)
            }

            // A page is filed at its day's midnight, so it carried the same
            // fault to the shelf: a year ago today, a day out.
            var lastYear = trip
            lastYear.tripID = UUID()
            lastYear.start = here(3, 10, year: 2026)
            lastYear.moments = []
            lastYear.journal = [JournalEntry(dayNumber: 5, date: here(3, 14, 0, year: 2026), city: "Huế",
                                             line: "Rain all day", tags: [], hasPhoto: false,
                                             author: lastYear.role)]
            let book = ShelvedTrip(summary: phone.summary,
                                   snapshot: (try? JSONEncoder().encode(lastYear)) ?? Data())
            land(in: "America/New_York")
            check("a page is remembered on its own day",
                  TripLibrary.memories(in: [book], on: here(3, 14)).map(\.words) == ["Rain all day"]
                      && TripLibrary.memories(in: [book], on: here(3, 13)).isEmpty)

            land(in: settled)
            check("and the checks are put back where they were",
                  Calendar.trip.timeZone.identifier == TimeZone.current.identifier)
        }

        print("— a trip nobody packed —")
        do {
            // What a first launch actually gets. The app ships with no trip
            // inside it, so this is the only branch `init` can take when
            // nothing is saved and no snapshot is handed in.
            Storage.forget("dithoi.trip.v3")
            let fresh = TripStore(
                                  sync: SyncCoordinator(transport: {
                                      let box = LoopbackSyncTransport(named: "checks-blank")
                                      box.latency = .zero
                                      box.erase()
                                      return box
                                  }()),
                                  letterPost: LoopbackLetterDropTransport(named: "checks-blank"),
                                  library: TripLibrary(key: "dithoi.library.checks-blank"))
            check("it starts with nowhere in it", fresh.legs.isEmpty)
            check("and nothing sealed", fresh.letters.isEmpty)
            check("and no pages", fresh.journal.isEmpty && fresh.expenses.isEmpty)
            check("and no budget to have spent", fresh.budget == 0)
            check("onboarding hasn't run", !fresh.hasOpened)
            check("and it knows nobody packed it", fresh.origin == .blank)
            check("nobody is named yet",
                  fresh.names.one.value.isEmpty && fresh.names.two.value.isEmpty)
            check("but a name is still never empty",
                  fresh.name(for: .one) == "Traveller one"
                      && fresh.name(for: .two) == "Traveller two")

            fresh.rename(.one, to: "Kim")
            check("naming yourself takes on a blank trip", fresh.name(for: .one) == "Kim")
            check("and the other slot stays a slot", fresh.name(for: .two) == "Traveller two")

            // `origin` is stored, so building the plan during onboarding must
            // not change the branch onboarding is standing in.
            fresh.addLeg(country: "Portugal", currency: .eur, firstStop: "Lisbon", nights: 4)
            check("the plan can be built from empty", fresh.legs.count == 1)
            check("adding a country doesn't refill the trip", fresh.origin == .blank)

            // A trip that arrived filled in is one that came off a snapshot,
            // which is the only way `.packed` is reachable now.
            Storage.forget("dithoi.trip.v3")
            let handed = TripStore(snapshot: CheckTrip.snapshot())
            check("a handed-over trip arrives filled in", handed.origin == .packed)
            check("and arrives with somewhere in it", !handed.legs.isEmpty)
        }

        print("— the mark —")
        do {
            // The design's three lists, transcribed once. Every size it names,
            // including the four iPad ones this iPhone-only app never emits —
            // the table is the design's and should be complete where it happens
            // to be unused.
            for pixels in [1024, 180, 167, 152] {
                check("\(pixels) takes the large cut", TripMarkCut.forIcon(pixels: pixels) == .large)
            }
            for pixels in [120, 87, 80, 76] {
                check("\(pixels) takes the medium cut", TripMarkCut.forIcon(pixels: pixels) == .medium)
            }
            for pixels in [60, 58, 40, 29] {
                check("\(pixels) takes the small cut", TripMarkCut.forIcon(pixels: pixels) == .small)
            }

            let cuts: [(TripMarkCut, Double, Double)] = [
                (.large, 30, 110), (.medium, 44, 130), (.small, 66, 164),
                (.circular, 56, 150), (.tinted, 34, 116), (.lockup, 14, 19)
            ]
            for (cut, stroke, radius) in cuts {
                check("\(cut.rawValue) is \(Int(stroke)) · r\(Int(radius))",
                      cut.strokeWidth == stroke && cut.dotRadius == radius)
            }

            // Deliberately not centred: "far enough along to read as a journey
            // underway, never centred."
            check("the dot sits on 635 of 1024",
                  TripMarkGeometry.iconProgress * 1024 == 635)
            check("which is 62%, and not the middle",
                  near(TripMarkGeometry.iconProgress, 0.62, 0.0005)
                      && TripMarkGeometry.iconProgress != 0.5)

            // What a scaled file gets wrong. These are the numbers that decide
            // whether the three cuts were worth having.
            for slot in IconSlot.iPhone(.any) {
                let scale = Double(slot.pixels) / 1024
                let stroke = slot.cut.strokeWidth * scale
                let radius = slot.cut.dotRadius * scale
                check("\(slot.pixels)px rule is \(String(format: "%.2f", stroke))px, not a grey smear",
                      stroke >= 2.5)
                check("\(slot.pixels)px dot is a dot, not a bulge in the rule",
                      radius > stroke)
                check("\(slot.pixels)px mark doesn't clip",
                      TripMarkGeometry.iconProgress * Double(slot.pixels) + radius <= Double(slot.pixels))
            }

            // Every slot has a file, every file has a slot, and no two slots
            // claim the same filename — the catalogue and the disk are one list.
            let slots = IconSlot.all
            check("the catalogue is 11 slots", slots.count == 11, "\(slots.count)")
            check("no two slots write the same file",
                  Set(slots.map(\.filename)).count == slots.count)
            check("the App Store slot is the only marketing one",
                  slots.filter { $0.idiom == "ios-marketing" }.count == 1)
            check("the appearance slots are one 1024 each",
                  IconSlot.iPhone(.dark).count == 1 && IconSlot.iPhone(.tinted).count == 1)
            // One file across the whole ramp, so it can't take the cut its own
            // pixel size asks for. See the comment on IconSlot.iPhone.
            check("and take the middle cut, so they survive 40px",
                  IconSlot.iPhone(.dark)[0].cut == .medium
                      && IconSlot.iPhone(.tinted)[0].cut == .medium)

            // The notification badge is a second axis from size — the design
            // says no green survives at that scale, and a generator keyed on
            // pixels alone would ship one.
            let badges = IconSlot.iPhone(.any).filter { $0.role == .notification }
            check("both 20pt slots go flat white on grey",
                  badges.count == 2 && badges.allSatisfy { $0.ground == .badge })
            check("and nothing else does",
                  IconSlot.iPhone(.any).filter { $0.ground == .badge }.count == 2)
            check("the tinted tile is two values and no hue",
                  MarkGround.tinted.background == 0x000000
                      && MarkGround.tinted.walked == 0xFFFFFF
                      && MarkGround.tinted.ahead == TripMarkInk.white(TripMarkInk.aheadFraction))

            // Day 1 has walked nothing; the last day is solid end to end with
            // the dot's centre exactly on the edge, which is what makes the
            // widget's half-leaving dot arithmetic rather than a fudge.
            check("day 1 of 61 is nothing walked",
                  TripMarkGeometry.progress(day: 1, of: 61) == 0)
            check("day 61 of 61 is the whole rule",
                  TripMarkGeometry.progress(day: 61, of: 61) == 1)
            check("day 38 of 61 is 37/60",
                  near(TripMarkGeometry.progress(day: 38, of: 61), 37.0 / 60.0, 1e-12))
            check("a one-day trip is already over",
                  TripMarkGeometry.progress(day: 1, of: 1) == 1)
            check("and days outside the trip clamp",
                  TripMarkGeometry.progress(day: 0, of: 61) == 0
                      && TripMarkGeometry.progress(day: 62, of: 61) == 1)
            let finalDay = TripMarkGeometry(cut: .lockup, progress: 1)
            check("on the last day the dot's centre is on the frame edge",
                  finalDay.dotX == finalDay.width)
            // Which is a flourish only where there is an edge to leave through.
            check("the tile cuts bleed and the lockup doesn't",
                  TripMarkCut.large.bleeds && TripMarkCut.circular.bleeds
                      && TripMarkCut.tinted.bleeds && !TripMarkCut.lockup.bleeds)
        }

        print("— what the widget is told —")
        do {
            Storage.forget("dithoi.trip.v3")
            let day12 = TripStore(snapshot: CheckTrip.snapshot(),
                                  sync: SyncCoordinator(transport: LoopbackSyncTransport(named: "checks-widget")),
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-widget"))

            /// The trip as it will be on a given day, without moving the trip.
            func onDay(_ day: Int) -> WidgetSnapshot {
                day12.widgetSnapshot(on: day12.date(forDay: day))
            }

            let twelve = onDay(12)
            check("day 12 is Chiang Mai", twelve.city == "Chiang Mai", twelve.city)
            check("with Hanoi 9 days off",
                  twelve.nextCity == "Hanoi" && twelve.daysUntilNextCity == 9,
                  "\(twelve.nextCity ?? "—") in \(twelve.daysUntilNextCity ?? -1)")
            check("and it says so in one sentence",
                  twelve.headline == "Chiang Mai · 9 days until Hanoi", twelve.headline)
            check("the kicker is the app's own line",
                  twelve.kicker == "Day 12 of 61", twelve.kicker)

            // The design's widget prints "Hội An · 11 days until Seoul" on day
            // 38. Hội An runs 32–41 and South Korea opens on 47, so it is 9 —
            // the "61 days over a 72-day range" bug, one screen later. Compute.
            let thirtyEight = onDay(38)
            check("day 38 is Hội An · 9 days until Seoul (the design says 11)",
                  thirtyEight.headline == "Hội An · 9 days until Seoul",
                  thirtyEight.headline)

            // Already in the last country: fall through to the next segment, so
            // the line still says something.
            let fifty = onDay(50)
            check("day 50 is Seoul, with Busan 5 days off",
                  fifty.city == "Seoul" && fifty.nextCity == "Busan" && fifty.daysUntilNextCity == 5,
                  "\(fifty.headline)")

            // The last stop has no next place, and the clause is dropped rather
            // than invented. Day 61 is also inside no segment — `endDay` is the
            // day they leave — so this is the check that keeps the final
            // morning from reading "—".
            let last = onDay(61)
            check("the last day names nowhere else",
                  last.nextCity == nil && last.headline == "Jeju", last.headline)
            check("and the rule is solid", last.progress == 1)
            check("the app agrees about where they are on the way home",
                  day12.city(forDay: 61) == "Jeju" && day12.city(forDay: 62) == "Jeju",
                  day12.city(forDay: 61))

            // A day past the end. `dayNumber` clamps, `phase` does not.
            let afterwards = day12.widgetSnapshot(on: day12.date(forDay: 70))
            check("past the end it says they're home",
                  afterwards.phase == .after && afterwards.dayNumber == 61
                      && afterwards.kicker == "Home · 61 days done", afterwards.kicker)
            check("and stops naming a next place", afterwards.nextCity == nil)
            let dayTrip = TripStore(storeKey: nil, ritual: SilentRitualScheduler())
            dayTrip.setDayCount(1)
            let dayTripHome = dayTrip.widgetSnapshot(on: dayTrip.date(forDay: 3))
            check("a one-day trip is one day done",
                  dayTripHome.kicker == "Home · 1 day done", dayTripHome.kicker)

            // Before departure the next stop *is* the current city, so counting
            // down to it twice would read as two journeys.
            let before = day12.widgetSnapshot(on: day12.date(forDay: -5))
            check("before departure it counts down",
                  before.phase == .before && before.kicker == "6 days to go", before.kicker)
            check("and holds the dot back, because nothing is walked yet",
                  !before.showsDot && before.progress == 0)
            check("naming the first stop once",
                  before.headline == "Bangkok" && before.nextCity == nil, before.headline)
            let eve = day12.widgetSnapshot(on: day12.date(forDay: 0))
            check("the night before is Tomorrow", eve.kicker == "Tomorrow", eve.kicker)

            // The published run: today first, one entry per day, and it stops
            // once there is nothing left to say.
            let days = day12.widgetSnapshots
            check("it publishes 24 days ahead", days.count == AppGroup.horizon, "\(days.count)")
            check("starting today", days[0].dayNumber == 12)
            check("one calendar day apart",
                  zip(days, days.dropFirst()).allSatisfy {
                      Calendar.trip.days(from: $0.date, to: $1.date) == 1
                  })
            check("and a future entry moves the city, not just the number",
                  days.contains { $0.city == "Hanoi" })

            day12.setStart(Calendar.trip.date(byAdding: .day, value: -59, to: day12.now) ?? day12.now)
            let tail = day12.widgetSnapshots
            check("near the end it stops at the last thing worth saying",
                  tail.count < AppGroup.horizon && tail[tail.count - 1].phase == .after,
                  "\(tail.count)")

            // A wire format between two processes. A decoder that quietly drops
            // `nextCity` would pin a stale city on the Home Screen forever, and
            // nothing on any screen in the app would show it.
            let wire = try? JSONEncoder().encode(days)
            let back = wire.flatMap { try? JSONDecoder().decode([WidgetSnapshot].self, from: $0) }
            check("it survives the trip through JSON", back == days)
        }

        print("— what is already on the phone —")
        do {
            func summary(_ change: (inout TripSnapshot) -> Void = { _ in }) -> String {
                var snapshot = CheckTrip.snapshot()
                change(&snapshot)
                return TripStore(storeKey: nil, snapshot: snapshot,
                                 ritual: SilentRitualScheduler()).packedSummary
            }

            let packed = summary()
            check("a packed trip names the days, the countries and the budget",
                  packed.hasPrefix("61 days, 3 countries, ")
                      && packed.hasSuffix(". It's all already on the phone."),
                  packed)

            // The bug. A trip typed from scratch has no countries and no
            // budget, and the sentence stated both as though nought were an
            // answer — then promised that all of it was already on the phone.
            let nothing = summary {
                $0.itinerary = ItineraryDocument(legs: [])
                $0.budget = 0
            }
            check("with nothing in it, no count of nothing is stated",
                  !nothing.contains("0 countries") && !nothing.contains("countr")
                      && !nothing.contains("€0"),
                  nothing)
            check("and nothing is promised about what's on the phone",
                  !nothing.contains("already on the phone"), nothing)
            check("but it still says how long the trip is",
                  nothing == "61 days. Nothing else is settled yet, and nothing has to be.",
                  nothing)

            // Nothing forced the noun to agree, so this read "1 countries" —
            // the "One days in" bug, in the numeral branch.
            let single = summary { $0.itinerary = ItineraryDocument(legs: Array($0.itinerary.legs.prefix(1))) }
            check("one country is singular",
                  single.contains("1 country") && !single.contains("1 countries"),
                  single)

            // Each clause drops on its own, and the promise survives either one
            // surviving: it is about what was named, not about the itinerary.
            let unbudgeted = summary { $0.budget = 0 }
            check("a trip with no budget doesn't price itself at nought",
                  !unbudgeted.contains("€0") && unbudgeted.contains("3 countries"),
                  unbudgeted)
            check("and still says it's on the phone, because something is",
                  unbudgeted.hasSuffix("It's all already on the phone."), unbudgeted)

            let unplanned = summary { $0.itinerary = ItineraryDocument(legs: []) }
            check("a trip with a budget and nowhere to go keeps the budget",
                  !unplanned.contains("countr")
                      && unplanned.hasSuffix("It's all already on the phone."),
                  unplanned)

            // `dayCount` clamps to 1...3650, so one day is reachable and is the
            // other half of the agreement.
            let oneDay = summary { $0.dayCount = 1 }
            check("a one-day trip is one day",
                  oneDay.hasPrefix("1 day, "), oneDay)
        }

        print("— a line spent before the trip had anywhere in it —")
        do {
            let fixture = CheckTrip.snapshot()
            /// Day 12, with the ledger emptied and — unless asked otherwise —
            /// the itinerary taken out, which is the state every trip starts
            /// in: `TripStore.init` always seeds a blank one.
            func blank(withItinerary keep: Bool = false) -> TripStore {
                var snapshot = fixture
                if !keep { snapshot.itinerary = ItineraryDocument(legs: []) }
                let made = TripStore(storeKey: nil, snapshot: snapshot,
                                     clock: { Calendar.trip.date(byAdding: .day, value: 11,
                                                                 to: fixture.start)! },
                                     ritual: SilentRitualScheduler())
                made.expenses.removeAll()
                return made
            }

            let nowhere = blank()
            check("a screen still has a label to draw",
                  nowhere.currentCountry == TripStore.unknownPlace, nowhere.currentCountry)
            check("but a record is stamped with nothing at all",
                  nowhere.countryNow.isEmpty, "'\(nowhere.countryNow)'")

            nowhere.add(Expense(date: nowhere.now, amount: 250, currency: .thb, payer: .one,
                                split: .evenly, note: "noodles", country: nowhere.countryNow))
            let line = nowhere.expenses.live[0]
            check("so the em-dash never reaches the ledger",
                  line.country.isEmpty && line.country != TripStore.unknownPlace,
                  "'\(line.country)'")
            check("and nothing claims to know where it was spent",
                  nowhere.country(of: line) == nil)

            // The point of resolving rather than stamping: the money was spent
            // in Thailand whether or not Thailand had been typed in yet.
            let later = blank(withItinerary: true)
            later.add(line)
            check("once the itinerary exists the line joins the country it was spent in",
                  later.country(of: line) == "Thailand", later.country(of: line) ?? "nil")
            check("and shows up in what that country cost",
                  later.spent(inCountry: "Thailand").map { Int($0.local) } == 250,
                  "\(later.spent(inCountry: "Thailand")?.local ?? -1)")
            check("and in the per-day line",
                  later.perDayByCountry.contains { $0.country == "Thailand" },
                  "\(later.perDayByCountry.map(\.country))")

            // A ledger saved by the build that let the label through.
            var legacy = line
            legacy.country = TripStore.unknownPlace
            check("a line already stamped with the em-dash resolves the same way",
                  later.country(of: legacy) == "Thailand", later.country(of: legacy) ?? "nil")

            // And the other half: a stamp is a record, not a guess. Dragging a
            // stop must not re-file what was already spent.
            // Dated in Korea, so the plan and the stamp disagree.
            let dragged = blank(withItinerary: true)
            var stamped = line
            stamped.country = "Thailand"
            stamped.date = dragged.date(forDay: 60)
            check("a stamped line is never re-resolved",
                  dragged.country(of: stamped) == "Thailand"
                      && dragged.leg(forDay: dragged.dayNumber(for: stamped.date))?.country == "South Korea",
                  dragged.country(of: stamped) ?? "nil")

            // The last day of the trip falls inside no leg, the same half-open
            // gap `lastKnownSegment` exists for.
            var onTheWayHome = line
            onTheWayHome.date = later.date(forDay: 61)
            onTheWayHome.country = ""
            check("the morning they fly home still resolves",
                  later.country(of: onTheWayHome) == "South Korea",
                  later.country(of: onTheWayHome) ?? "nil")

            // A settlement carries the country it was raised in, and must not
            // carry the label either.
            let settling = blank()
            settling.add(Expense(date: settling.now, amount: 400, currency: .thb, payer: .one,
                                 split: .evenly, note: "room", country: settling.countryNow))
            let proposal = settling.proposeSettlement(note: "square up")
            check("a settlement raised with nowhere in the trip stamps nothing",
                  proposal?.country.isEmpty == true, "'\(proposal?.country ?? "nil")'")
        }

        print("— a page written before the trip had anywhere in it —")
        do {
            let fixture = CheckTrip.snapshot()
            /// Day 12, the itinerary taken out unless asked otherwise — the
            /// line's check above, for the journal.
            func blank(withItinerary keep: Bool = false) -> TripStore {
                var snapshot = fixture
                if !keep { snapshot.itinerary = ItineraryDocument(legs: []) }
                snapshot.journal = []
                return TripStore(storeKey: nil, snapshot: snapshot,
                                 clock: { Calendar.trip.date(byAdding: .day, value: 11,
                                                             to: fixture.start)! },
                                 ritual: SilentRitualScheduler())
            }
            func page(_ store: TripStore, day: Int, city: String) -> JournalEntry {
                JournalEntry(dayNumber: day, date: store.date(forDay: day), city: city,
                             line: "rain, then noodles", tags: [], hasPhoto: false,
                             author: store.role)
            }

            let nowhere = blank()
            check("a screen still has a label for the day",
                  nowhere.city(forDay: 12) == TripStore.unknownPlace, nowhere.city(forDay: 12))
            check("but a page is stamped with nothing at all",
                  nowhere.cityStamp(forDay: 12).isEmpty, "'\(nowhere.cityStamp(forDay: 12))'")
            nowhere.save(entry: page(nowhere, day: 12, city: nowhere.cityStamp(forDay: 12)))
            let written = nowhere.myEntries.first
            check("so the em-dash never reaches the journal",
                  written?.city.isEmpty == true, "'\(written?.city ?? "nil")'")
            check("and nothing claims to know where it was written",
                  written.map { nowhere.city(of: $0) == nil } == true)
            check("and tonight's tags draw on no history from nowhere",
                  nowhere.suggestedTags(forDay: 11).isEmpty, "\(nowhere.suggestedTags(forDay: 11))")

            let later = blank(withItinerary: true)
            let here = later.cityStamp(forDay: 12)
            if let written {
                later.journal = [written]
                check("once the itinerary exists the page joins the city it was written in",
                      !here.isEmpty && later.city(of: written) == here,
                      later.city(of: written) ?? "nil")
            }
            var legacy = page(later, day: 12, city: TripStore.unknownPlace)
            check("a page already stamped with the em-dash resolves the same way",
                  later.city(of: legacy) == here, later.city(of: legacy) ?? "nil")
            legacy.tags = ["food"]
            later.journal = [legacy]
            check("and counts as that city's when tags are suggested",
                  later.cityStamp(forDay: 13) == here && later.suggestedTags(forDay: 13) == ["food"],
                  "\(later.cityStamp(forDay: 13)): \(later.suggestedTags(forDay: 13))")

            // A stamp is a record, not a guess: where they were that night
            // doesn't change because a stop was dragged later.
            let stamped = page(later, day: 12, city: "Somewhere else")
            check("a stamped page is never re-resolved",
                  later.city(of: stamped) == "Somewhere else", later.city(of: stamped) ?? "nil")

            // The last day falls inside no segment, the half-open gap
            // `lastKnownSegment` exists for.
            let home = page(later, day: later.dayCount, city: "")
            check("the night they fly home still resolves",
                  later.city(of: home) == later.itinerary.allSegments.last?.primaryPlace,
                  later.city(of: home) ?? "nil")
        }

        print("— the Book tab before departure —")
        do {
            let fixture = CheckTrip.snapshot()
            func early(withItinerary keep: Bool = true) -> TripStore {
                var snapshot = fixture
                if !keep { snapshot.itinerary = ItineraryDocument(legs: []) }
                snapshot.journal = []
                return TripStore(storeKey: nil, snapshot: snapshot,
                                 clock: { Calendar.trip.date(byAdding: .day, value: -9,
                                                             to: fixture.start)! },
                                 ritual: SilentRitualScheduler())
            }
            let waiting = early()
            check("nine days early the screens still have a day 1 to draw",
                  waiting.dayNumber == 1 && waiting.isBeforeDeparture, "\(waiting.dayNumber)")
            check("but day 1 can't have a page yet", !waiting.canWritePage(forDay: 1))
            waiting.save(entry: JournalEntry(dayNumber: 1, date: waiting.date(forDay: 1),
                                             city: waiting.cityStamp(forDay: 1), line: "early",
                                             tags: [], hasPhoto: false, author: waiting.role))
            check("and the store refuses one, whoever asks",
                  waiting.myEntries.isEmpty, "\(waiting.myEntries.map(\.dayNumber))")

            let first = waiting.cityStamp(forDay: 1)
            check("the sentence names the first night's city",
                  !first.isEmpty
                      && waiting.bookNotYetLine == "The first one is written on your first night, in \(first). Nothing to fill in before then.",
                  waiting.bookNotYetLine)
            let unplanned = early(withItinerary: false)
            check("and with nowhere planned it promises no place, and no dash",
                  unplanned.bookNotYetLine == "The first one is written on your first night. Nothing to fill in before then.",
                  unplanned.bookNotYetLine)

            let during = TripStore(storeKey: nil, snapshot: fixture,
                                   clock: { Calendar.trip.date(byAdding: .day, value: 11,
                                                               to: fixture.start)! },
                                   ritual: SilentRitualScheduler())
            check("during the trip tonight and the nights behind can be written",
                  during.canWritePage(forDay: 12) && during.canWritePage(forDay: 1))
            check("and tomorrow can't", !during.canWritePage(forDay: 13))
            check("and nothing before day 1 ever can", !during.canWritePage(forDay: 0))
        }

        print("— the widget's link into tonight's page —")
        do {
            let url = QuickAction.tonightURL
            check("the link reads back as tonight's page",
                  QuickAction(url: url) == .writeTonight, url.absoluteString)
            check("and carries nothing: no path, no query",
                  url.path.isEmpty && url.query == nil && url.fragment == nil, url.absoluteString)
            check("a link this app didn't make is not an action",
                  QuickAction(url: URL(string: "dithoi://somewhere")!) == nil
                      && QuickAction(url: URL(string: "https://tonight")!) == nil)

            let fixture = CheckTrip.snapshot()
            let store = TripStore(storeKey: nil, snapshot: fixture,
                                  clock: { Calendar.trip.date(byAdding: .day, value: -3,
                                                              to: fixture.start)! },
                                  ritual: SilentRitualScheduler())
            let days = store.widgetSnapshots
            let before = days.first { $0.phase == .before }
            let during = days.first { $0.phase == .during }
            check("before departure a tap only opens the app",
                  before != nil && before?.tapURL == nil)
            check("once the trip is on it opens tonight's page",
                  during?.tapURL == QuickAction.tonightURL, during?.tapURL?.absoluteString ?? "nil")
            var closed = during
            closed?.isClosed = true
            check("and a closed trip has no tonight", closed != nil && closed?.tapURL == nil)
            var after = during
            after?.phase = .after
            check("nor a finished one", after != nil && after?.tapURL == nil)
        }

        print("— what today cost, in the money in hand —")
        do {
            let fixture = CheckTrip.snapshot()
            /// Day 12 of the packed trip, with the ledger emptied so each
            /// assertion below is about the lines it puts there itself.
            func onDayTwelve(legs keep: Bool = true) -> TripStore {
                var snapshot = fixture
                if !keep { snapshot.itinerary = ItineraryDocument(legs: []) }
                let made = TripStore(storeKey: nil, snapshot: snapshot,
                                     clock: { Calendar.trip.date(byAdding: .day, value: 11,
                                                                 to: fixture.start)! },
                                     ritual: SilentRitualScheduler())
                made.expenses.removeAll()
                return made
            }
            func spend(_ store: TripStore, _ amount: Double, _ currency: Currency,
                       _ note: String, kind: ExpenseKind = .spend, day: Int? = nil) {
                store.add(Expense(date: day.map { store.date(forDay: $0) } ?? store.now,
                                  amount: amount, currency: currency, payer: .one,
                                  split: .evenly, note: note, country: "Thailand", kind: kind))
            }

            let day12 = onDayTwelve()
            check("day 12 is spent in baht", day12.localCurrency == .thb, day12.localCurrency.code)
            check("a day with nothing on it is exact",
                  day12.spentTodayText == "฿0" && !day12.spentTodayIsConverted,
                  day12.spentTodayText)

            spend(day12, 250, .thb, "noodles")
            check("cash in the local currency is counted, and not approximated",
                  near(day12.spentTodayInLocal, 250) && day12.spentTodayText == "฿250"
                      && !day12.spentTodayIsConverted,
                  day12.spentTodayText)

            // The bug this exists for. It filtered on `currency == localCurrency`,
            // so a card payment left the figure at ฿250 — on the 30pt number
            // somebody had just tapped to add it.
            spend(day12, 20, .eur, "the flight")
            let euroInBaht = day12.inLocal(20, from: .eur)
            check("a payment in another currency moves the figure",
                  near(day12.spentTodayInLocal, 250 + euroInBaht, 0.5),
                  "\(Int(day12.spentTodayInLocal))")
            check("and it is no longer the local-cash-only answer",
                  !near(day12.spentTodayInLocal, 250, 1))
            check("saying it meant a rate, so it says so",
                  day12.spentTodayIsConverted && day12.spentTodayText.hasPrefix("≈"),
                  day12.spentTodayText)

            // What the figure must go on refusing.
            spend(day12, 500, .thb, "paid her back", kind: .transfer)
            check("a settlement between them is not spending",
                  near(day12.spentTodayInLocal, 250 + euroInBaht, 0.5),
                  "\(Int(day12.spentTodayInLocal))")

            spend(day12, 999, .thb, "yesterday", day: 11)
            check("and yesterday is not today",
                  near(day12.spentTodayInLocal, 250 + euroInBaht, 0.5),
                  "\(Int(day12.spentTodayInLocal))")

            let noodles = day12.expenses.live.first { $0.note == "noodles" }!
            day12.delete(noodles.id)
            check("a deleted line stops counting",
                  near(day12.spentTodayInLocal, euroInBaht, 0.5),
                  "\(Int(day12.spentTodayInLocal))")
            day12.restore(noodles.id)
            check("and counts again when it comes back",
                  near(day12.spentTodayInLocal, 250 + euroInBaht, 0.5),
                  "\(Int(day12.spentTodayInLocal))")

            // Baht carries no decimals, so the rounded branch is invisible on
            // the ordinary leg. It shows on one whose currency is the home one,
            // which is where an estimate would otherwise print its cents.
            let athome = onDayTwelve(legs: false)
            check("with nowhere in the trip the money in hand is the home one",
                  athome.localCurrency == .eur, athome.localCurrency.code)
            spend(athome, 20, .eur, "lunch")
            check("an exact euro figure keeps its cents",
                  athome.spentTodayText == "€20.00", athome.spentTodayText)
            spend(athome, 250, .thb, "cash")
            check("an estimate drops them, because ≈€26.43 argues with itself",
                  athome.spentTodayIsConverted && !athome.spentTodayText.contains("."),
                  athome.spentTodayText)
        }

        print("— the pace line, with and without a budget —")
        do {
            // A budget of nought is allowed, and the line under "Spent today"
            // used to judge against it anyway: "≈ €0 · under pace" on an
            // empty day, and "over pace" for anything at all against a day
            // worth nothing.
            let fixture = CheckTrip.snapshot()
            func onDayTwelve(budget: Double, legs keep: Bool = true) -> TripStore {
                var snapshot = fixture
                if !keep { snapshot.itinerary = ItineraryDocument(legs: []) }
                let made = TripStore(storeKey: nil, snapshot: snapshot,
                                     clock: { Calendar.trip.date(byAdding: .day, value: 11,
                                                                 to: fixture.start)! },
                                     ritual: SilentRitualScheduler())
                made.expenses.removeAll()
                made.budget = budget
                return made
            }
            func spend(_ store: TripStore, _ amount: Double, _ currency: Currency) {
                store.add(Expense(date: store.now, amount: amount, currency: currency, payer: .one,
                                  split: .evenly, note: "pace", country: "Thailand"))
            }

            let budgeted = onDayTwelve(budget: 8_000)
            check("the fixture's home money is not the baht in hand",
                  budgeted.homeCurrency != budgeted.localCurrency, budgeted.homeCurrency.code)
            check("an empty day on a budget is only the verdict",
                  budgeted.paceNote == "under pace", budgeted.paceNote ?? "nil")
            spend(budgeted, 250, .thb)
            check("baht on a budget is converted, and says so",
                  budgeted.paceNote?.hasPrefix("≈ ") == true
                      && budgeted.paceNote?.hasSuffix(" · under pace") == true,
                  budgeted.paceNote ?? "nil")
            spend(budgeted, 200_000, .thb)
            check("and a day past what a day is worth is over",
                  budgeted.paceNote?.hasSuffix(" · over pace") == true, budgeted.paceNote ?? "nil")

            let byCard = onDayTwelve(budget: 8_000)
            spend(byCard, 20, .eur)
            check("home money spent abroad needs no rate, so no ≈",
                  byCard.paceNote == "\(byCard.homeText(20)) · under pace", byCard.paceNote ?? "nil")

            let unbudgeted = onDayTwelve(budget: 0)
            check("no budget and nothing spent says nothing", unbudgeted.paceNote == nil,
                  unbudgeted.paceNote ?? "nil")
            spend(unbudgeted, 250, .thb)
            check("no budget is never a verdict",
                  unbudgeted.paceNote?.contains("pace") == false
                      && unbudgeted.paceNote?.hasPrefix("≈ ") == true,
                  unbudgeted.paceNote ?? "nil")

            let atHome = onDayTwelve(budget: 0, legs: false)
            spend(atHome, 20, .eur)
            check("no budget, in home money, repeats nothing",
                  atHome.paceNote == nil, atHome.paceNote ?? "nil")
            atHome.budget = 8_000
            check("and with one it is the verdict alone",
                  atHome.paceNote == "under pace", atHome.paceNote ?? "nil")
        }

        print("— the meeting sentence —")
        do {
            // "Meeting point set at The bridge's  if you lose each other."
            // The possessive belonged to the detail, and was drawn without one.
            let meeting = TripStore(storeKey: nil, ritual: SilentRitualScheduler())
            check("nowhere agreed asks for somewhere",
                  meeting.meetingLine.hasPrefix("No meeting point yet"), meeting.meetingLine)

            meeting.setMeetingPoint(MeetingPoint(place: "The bridge", detail: "", localScript: "",
                                                 setAt: meeting.now))
            check("a place with no detail reads as a sentence",
                  meeting.meetingLine == "Meeting point set at The bridge if you lose each other.",
                  meeting.meetingLine)

            meeting.setMeetingPoint(MeetingPoint(place: "The bridge", detail: "   ", localScript: "",
                                                 setAt: meeting.now))
            check("and spaces are no detail",
                  meeting.meetingLine == "Meeting point set at The bridge if you lose each other.",
                  meeting.meetingLine)

            meeting.setMeetingPoint(MeetingPoint(place: "The bridge", detail: "north end",
                                                 localScript: "", setAt: meeting.now))
            check("a detail takes the possessive",
                  meeting.meetingLine == "Meeting point set at The bridge's north end if you lose each other.",
                  meeting.meetingLine)
        }

        print("— the meeting point, from where you're standing —")
        do {
            // Separated said "700 m north-east of the meeting point" over a
            // bearing *to* the meeting point: the opposite way, at 2am.
            let you = (18.7900, 98.9800)
            let gate = (18.7950, 98.9850)  // north-east of you
            check("the compass point is the way to walk",
                  Geo.compassPoint(you.0, you.1, gate.0, gate.1) == "north-east",
                  Geo.compassPoint(you.0, you.1, gate.0, gate.1))
            check("and from the gate, back the other way",
                  Geo.compassPoint(gate.0, gate.1, you.0, you.1) == "south-west")
            check("a point due north is north",
                  Geo.compassPoint(0, 0, 1, 0) == "north" && Geo.compassPoint(0, 0, 0, 1) == "east")
            let seven = Measurement(value: 700, unit: UnitLength.meters)
            check("the sentence is about the meeting point, from you",
                  MeetingPoint.fromHere(seven, compass: "north-east") == "700 m north-east of you",
                  MeetingPoint.fromHere(seven, compass: "north-east"))
            check("and with no compass point it is only a distance",
                  MeetingPoint.fromHere(seven, compass: nil) == "700 m away")

            // A pin is a position, and the point carries it to the other phone.
            let pinned = TripStore(storeKey: nil, ritual: SilentRitualScheduler())
            pinned.setMeetingPoint(MeetingPoint(place: "Wat Phra Singh", detail: "north gate",
                                                localScript: "", setAt: pinned.now,
                                                latitude: gate.0, longitude: gate.1))
            check("setting a pinned point keeps the pin",
                  pinned.meeting.hasLocation && pinned.meeting.latitude == gate.0)
            check("and the history remembers it with the place",
                  pinned.meetingPlaces.first?.hasLocation == true)
            check("and the payload carries it",
                  pinned.payload.meetingPoint.value.latitude == gate.0)

            // Separated is offered for somewhere to go, or for numbers to call.
            let blank = TripStore(storeKey: nil, ritual: SilentRitualScheduler())
            check("a blank trip with nowhere known offers no Separated",
                  !blank.canStartSeparated)
            blank.setMeetingPoint(MeetingPoint(place: "The bridge", detail: "", localScript: "",
                                               setAt: blank.now))
            check("a meeting point is enough to offer it", blank.canStartSeparated)

            // Tracking follows the pin: without one, there is nothing to
            // measure to and "Finding you…" never ends.
            blank.startSeparated()
            check("an unpinned point doesn't track", !blank.location.isTracking)
            blank.setMeetingPoint(MeetingPoint(place: "The bridge", detail: "", localScript: "",
                                               setAt: blank.now, latitude: gate.0, longitude: gate.1))
            blank.followMeetingPointIfPinned()
            check("a pin arriving mid-separation starts it", blank.location.isTracking)
            blank.endSeparated()
            check("and finding each other stops it", !blank.location.isTracking)

            // A closed trip has nobody out there to find. The buttons asked
            // only whether there was somewhere to go. Both reasons to offer it
            // are here, a point and a country, so neither can answer for it.
            let finished = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                     clock: { CheckTrip.date(day: 12, hour: 20, minute: 0,
                                                             start: CheckTrip.snapshot().start) },
                                     ritual: SilentRitualScheduler(),
                                     library: TripLibrary(key: "dithoi.library.checks-separated-closed"))
            check("the open trip offers Separated",
                  finished.canStartSeparated && finished.hasCurrentMeetingPoint)
            finished.closeTrip()
            check("the closed one doesn't, with a point and a country both on file",
                  !finished.canStartSeparated && finished.hasCurrentMeetingPoint
                      && CountryFacts.lookup(finished.currentCountry) != nil)
            finished.startSeparated()
            check("and starting it anyway changes nothing",
                  !finished.isSeparated && !finished.location.isTracking)
        }

        print("— the next country's card, before the border —")
        do {
            // Thailand is days 1–20, Vietnam 21–46, South Korea 47–60.
            let fixture = CheckTrip.snapshot()
            func on(_ day: Int, _ snapshot: TripSnapshot? = nil) -> TripStore {
                TripStore(storeKey: nil, snapshot: snapshot ?? fixture,
                          clock: { CheckTrip.date(day: day, hour: 12, minute: 0, start: fixture.start) },
                          ritual: SilentRitualScheduler(),
                          library: TripLibrary(key: "dithoi.library.checks-next-country"))
            }
            func reads(_ store: TripStore) -> String {
                store.nextCountryCard.map { "\($0.facts.country), day \($0.day), in \($0.days)" } ?? "nil"
            }
            check("three days out there is only the country they're in",
                  reads(on(18)) == "nil", reads(on(18)))
            check("two days out the next one is there too",
                  reads(on(19)) == "Vietnam, day 21, in 2", reads(on(19)))
            check("and on the last day", reads(on(20)) == "Vietnam, day 21, in 1", reads(on(20)))
            check("while the current one stays the current one",
                  on(20).currentCountry == "Thailand", on(20).currentCountry)
            check("once they've crossed, it is simply where they are",
                  reads(on(21)) == "nil" && on(21).currentCountry == "Vietnam", reads(on(21)))
            check("the last country has nothing after it",
                  reads(on(59)) == "nil" && reads(on(60)) == "nil" && reads(on(61)) == "nil", reads(on(60)))

            // Before departure `dayNumber` is pinned to 1, so a short first
            // country would announce the second one from the sofa.
            var short = fixture
            short.itinerary.legs[0].segments = [Segment(title: "Bangkok", startDay: 1, endDay: 3)]
            short.itinerary.legs[1].segments = [Segment(title: "Hanoi", startDay: 3, endDay: 47)]
            check("on day 1 of a two-night country the next one shows",
                  reads(on(1, short)) == "Vietnam, day 3, in 2", reads(on(1, short)))
            check("but not before they've left", reads(on(-4, short)) == "nil", reads(on(-4, short)))

            var unknown = fixture
            unknown.itinerary.legs[1].country = "Wakanda"
            check("a country the app can't speak for draws nothing",
                  reads(on(20, unknown)) == "nil", reads(on(20, unknown)))
            var same = fixture
            same.itinerary.legs[1].country = " thailand"
            check("nor does more of the same country, however it's typed",
                  reads(on(20, same)) == "nil", reads(on(20, same)))

            let closed = on(20)
            closed.closeTrip()
            check("nor a border on a closed trip", reads(closed) == "nil", reads(closed))

            // Today's "Thailand is done" links to where they are now.
            let thailand = fixture.itinerary.legs[0]
            check("a finished country hands over to the one they're in",
                  on(21).arrivedCountryCard(after: thailand)?.country == "Vietnam")
            check("not to itself", on(20).arrivedCountryCard(after: thailand) == nil)
            check("nor to one the app can't speak for",
                  on(21, unknown).arrivedCountryCard(after: thailand) == nil)

            check("a card says what is on it",
                  CountryFacts.lookup("Vietnam")?.cardContents == "Emergency numbers · two sentences · plugs",
                  CountryFacts.lookup("Vietnam")?.cardContents ?? "nil")
            check("and doesn't promise phrases it hasn't got",
                  CountryFacts.lookup("Sri Lanka")?.cardContents == "Emergency numbers · plugs",
                  CountryFacts.lookup("Sri Lanka")?.cardContents ?? "nil")
        }

        print("— the meeting point goes stale —")
        do {
            // Three days and one country later Today still said "Wat Phra
            // Singh · set 08:12", Papers offered it for today, and Separated
            // measured 600 km to it all night. The fixture agrees it on day 12
            // at 08:12, in Chiang Mai.
            let fixture = CheckTrip.snapshot()
            func at(day: Int, _ hour: Int, _ minute: Int = 0) -> TripStore {
                TripStore(storeKey: nil, snapshot: fixture,
                          clock: { CheckTrip.date(day: day, hour: hour, minute: minute, start: fixture.start) },
                          ritual: SilentRitualScheduler())
            }

            let evening = at(day: 12, 20)
            check("agreed this morning, it is tonight's",
                  evening.meetingStanding == .tonight && evening.hasCurrentMeetingPoint,
                  "\(evening.meetingStanding)")
            check("and says when it was set",
                  evening.meetingSetLine == "set 08:12", evening.meetingSetLine ?? "nil")
            check("with no question in the sentence",
                  evening.meetingLine.hasPrefix("Meeting point set at Wat Phra Singh's"), evening.meetingLine)

            let smallHours = at(day: 13, 1)
            check("at one in the morning it is still tonight's",
                  smallHours.meetingStanding == .tonight, "\(smallHours.meetingStanding)")

            let nextMorning = at(day: 13, 9)
            check("the morning after, it is yesterday's",
                  nextMorning.meetingStanding == .earlier(nights: 1), "\(nextMorning.meetingStanding)")
            check("still the point to go to",
                  nextMorning.hasCurrentMeetingPoint && nextMorning.canStartSeparated)
            check("and asks whether it still is",
                  nextMorning.meetingSetLine == "set yesterday · still right?"
                      && nextMorning.meetingNeedsConfirming,
                  nextMorning.meetingSetLine ?? "nil")
            check("in a sentence that ends on the question",
                  nextMorning.meetingLine.hasPrefix("Since yesterday the meeting point has been Wat Phra Singh's north gate")
                      && nextMorning.meetingLine.hasSuffix("Still right for tonight?"),
                  nextMorning.meetingLine)

            let later = at(day: 15, 9)
            let weekday = later.meeting.setAt.text("EEEE")
            check("three nights on it names the day",
                  later.meetingStanding == .earlier(nights: 3)
                      && later.meetingSetLine == "set on \(weekday) · still right?"
                      && later.meetingLine.hasPrefix("Since \(weekday) the meeting point"),
                  later.meetingSetLine ?? "nil")

            // "Still here" is the same write as choosing it.
            nextMorning.confirmMeetingPoint()
            check("still here makes it tonight's again",
                  nextMorning.meetingStanding == .tonight
                      && nextMorning.meeting.setAt == nextMorning.now
                      && nextMorning.meeting.place == "Wat Phra Singh",
                  "\(nextMorning.meetingStanding)")
            check("and the stamp travels, so the other phone takes it",
                  nextMorning.payload.meetingPoint.updatedAt == nextMorning.now)

            let elsewhere = at(day: 17, 9)
            let was = elsewhere.lastKnownSegment(forDay: 12)?.primaryPlace ?? "?"
            check("in the next stop it is somewhere else's",
                  elsewhere.meetingStanding == .elsewhere(was: was, nights: 5),
                  "\(elsewhere.meetingStanding)")
            check("and not the point to go to",
                  !elsewhere.hasCurrentMeetingPoint && elsewhere.meetingSetLine == nil
                      && !elsewhere.meetingNeedsConfirming)
            check("the sentence asks for one here and names the last",
                  elsewhere.meetingLine.hasPrefix("No meeting point in \(elsewhere.meetingHere) yet — the last one was in \(was)."),
                  elsewhere.meetingLine)
            check("a stop's name, never the dash", elsewhere.meetingHere != TripStore.unknownPlace
                      && !elsewhere.meetingHere.isEmpty, elsewhere.meetingHere)
            check("the country's numbers still offer Separated", elsewhere.canStartSeparated)
            elsewhere.location.record(CLLocation(latitude: 19.9, longitude: 99.8))
            check("but no distance is measured to the old stop's gate",
                  elsewhere.distanceToMeetingPoint == nil && elsewhere.bearingToMeetingPoint == nil)
            elsewhere.startSeparated()
            check("and nothing is followed towards it", !elsewhere.location.isTracking)
            elsewhere.endSeparated()

            // The plan is what's out of date when they agreed somewhere this
            // morning in a stop the itinerary has them reaching tomorrow.
            let early = at(day: 16, 9)
            early.setMeetingPoint(MeetingPoint(place: "Clock tower", detail: "", localScript: "",
                                               setAt: early.now))
            check("a point agreed today is tonight's, whatever the plan says",
                  early.meetingStanding == .tonight)

            let blank = TripStore(storeKey: nil, ritual: SilentRitualScheduler())
            check("nobody agreeing one is still none",
                  blank.meetingStanding == .none && !blank.hasCurrentMeetingPoint
                      && blank.meetingSetLine == nil)
            blank.confirmMeetingPoint()
            check("and still here confirms nothing", blank.meetingStanding == .none)
        }

        print("— Today together names the next hour —")
        do {
            // At 6pm the panel still named the 8am breakfast: it was
            // `orderedItems.first`. Day 12's hours are 07:30, 10:00, 12:00
            // and 19:00.
            let fixture = CheckTrip.snapshot()
            func at(_ hour: Int, _ minute: Int = 0, day: Int = 12) -> TripStore {
                TripStore(storeKey: nil, snapshot: fixture,
                          clock: { CheckTrip.date(day: day, hour: hour, minute: minute, start: fixture.start) },
                          ritual: SilentRitualScheduler())
            }
            func reads(_ store: TripStore) -> String {
                guard let together = store.todayTogether else { return "nil" }
                return "\(together.item.title) · \(together.timing)"
            }

            let dawn = at(7)
            check("before the first hour, the first one is next",
                  dawn.todayTogether?.item.title == "Breakfast at the corner shophouse"
                      && dawn.todayTogether?.timing == .next("07:30"), reads(dawn))
            let breakfast = at(7, 45)
            check("an hour under way is now",
                  breakfast.todayTogether?.timing == .now
                      && breakfast.todayTogether?.item.title == "Breakfast at the corner shophouse",
                  reads(breakfast))
            let gap = at(9)
            check("an hour and a half on, it's the next one",
                  gap.todayTogether?.item.title == "Buy water guns"
                      && gap.todayTogether?.timing == .next("10:00"), reads(gap))
            let noon = at(12, 10)
            check("at ten past twelve the moat is now",
                  noon.todayTogether?.item.title == "The moat, anticlockwise"
                      && noon.todayTogether?.timing == .now, reads(noon))
            let six = at(18)
            check("at six it names the evening, not the breakfast",
                  six.todayTogether?.item.title == "Tha Phae Gate"
                      && six.todayTogether?.timing == .next("19:00"), reads(six))
            let late = at(23)
            check("with every hour behind them it stays on the last",
                  late.todayTogether?.item.title == "Tha Phae Gate"
                      && late.todayTogether?.timing == .lastTonight, reads(late))

            let untimed = at(12, day: 30)
            untimed.addItem(time: "after dark", title: "The lantern street", note: "", toDay: 30)
            check("a day with no clock times names its first hour, unclaimed",
                  untimed.todayTogether?.item.title == "The lantern street"
                      && untimed.todayTogether?.timing == .untimed, reads(untimed))
            let empty = at(12, day: 31)
            check("and a day with no hours has nothing", empty.todayTogether == nil)
        }

        print("— the letter card is the night's —")
        do {
            // "A letter opened itself here" showed the newest opened letter on
            // every day after, pushing the day down for weeks. Letter 4 opened
            // on day 9 at 17:02.
            let fixture = CheckTrip.snapshot()
            func at(day: Int, _ hour: Int) -> TripStore {
                TripStore(storeKey: nil, snapshot: fixture,
                          clock: { CheckTrip.date(day: day, hour: hour, start: fixture.start) },
                          ritual: SilentRitualScheduler())
            }
            check("the evening it opened, it's on Today",
                  at(day: 9, 21).letterOfTheNight?.number == 4)
            check("at two in the morning it is still that night's",
                  at(day: 10, 2).letterOfTheNight?.number == 4)
            check("the morning after, it has gone to the letters row",
                  at(day: 10, 10).letterOfTheNight == nil && at(day: 10, 10).newestOpenLetter?.number == 4)
            check("and three days on there is no card", at(day: 12, 12).letterOfTheNight == nil)
        }

        print("— a closed trip takes no meeting point —")
        do {
            // Today opened the picker on a read-only trip and played a
            // success haptic over a write that went nowhere.
            let store = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                  ritual: SilentRitualScheduler())
            let before = store.meeting
            check("a live trip sets one",
                  store.setMeetingPoint(MeetingPoint(place: "The bridge", detail: "", localScript: "",
                                                     setAt: store.now)))
            store.closeTrip()
            let refused = store.setMeetingPoint(MeetingPoint(place: "Clock tower", detail: "",
                                                             localScript: "", setAt: store.now))
            check("a closed one refuses, and says so",
                  !refused && store.meeting.place == "The bridge" && before.place != "Clock tower")
            check("and remembers nothing new",
                  !store.meetingPlaces.contains { $0.placeKey == "clock tower" })
        }

        print("— before you go —")
        do {
            // The countdown said the first stop and the itinerary and nothing
            // that is useful in the last week. Each line is worked out.
            let fixture = CheckTrip.snapshot()
            func out(_ days: Int, _ edit: (inout TripSnapshot) -> Void = { _ in }) -> TripStore {
                var snapshot = fixture
                edit(&snapshot)
                return TripStore(storeKey: nil, snapshot: snapshot,
                                 clock: { CheckTrip.date(day: 1 - days, hour: 10, start: fixture.start) },
                                 ritual: SilentRitualScheduler())
            }
            let eight = out(8)
            check("eight days out it isn't there yet",
                  eight.phase == .before(daysUntil: 8) && eight.departureLines.isEmpty, "\(eight.phase)")
            let week = out(7)
            let lines = week.departureLines
            check("a week out it is", week.phase == .before(daysUntil: 7)
                      && lines.map(\.kind) == [.papers, .cards, .money, .secondPhone],
                  "\(lines.map(\.kind))")
            let documents = week.documents.count
            check("papers counts the documents and says the passports have no scans",
                  lines.first?.detail == "\(documents) · passports not scanned",
                  lines.first?.detail ?? "nil")
            check("the cards are counted",
                  lines[1].detail == Formatting.spelledCount(week.orderedShowCards.count, "card", spellingUpTo: 0),
                  lines[1].detail)
            check("the money is the budget and the currencies on the way",
                  lines[2].detail == "\(week.homeTextRounded(week.budget)) · 3 currencies", lines[2].detail)
            check("and this build's second phone isn't connected",
                  lines[3].detail == "not connected"
                      && week.departureLettersNote == "Letters from home reach a paired phone only.")

            let noLedger = out(3) { $0.features.sharedLedger = false }
            check("no ledger, no money line",
                  !noLedger.departureLines.contains { $0.kind == .money })
            let noBudget = out(3) { $0.budget = 0 }
            check("no budget says so",
                  noBudget.departureLines.first { $0.kind == .money }?.detail == "no budget yet")
            let bare = out(3) { $0.documents = []; $0.showCards = [] }
            check("nothing in Papers is none yet",
                  bare.departureLines.first?.detail == "none yet"
                      && bare.departureLines[1].detail == "none yet")
            check("on the trip it is gone", TripStore(storeKey: nil, snapshot: fixture,
                                                      ritual: SilentRitualScheduler()).departureLines.isEmpty)

            typealias Line = TripStore.DepartureLine
            check("documents without a passport are only counted",
                  Line.papersDetail(documents: 2, passports: 0, scannedPassports: 0) == "2 documents")
            check("one passport, scanned",
                  Line.papersDetail(documents: 3, passports: 1, scannedPassports: 1) == "3 · passport scanned")
            check("one passport, not",
                  Line.papersDetail(documents: 1, passports: 1, scannedPassports: 0) == "1 · passport not scanned")
            check("two, one scanned",
                  Line.papersDetail(documents: 6, passports: 2, scannedPassports: 1)
                      == "6 · 1 of 2 passports scanned")
        }

        print("— the picker sorts places by stop, and forgets on both phones —")
        do {
            // `meetingPlaces` grew for the whole trip, unsorted by city, and a
            // place could never be forgotten. Bangkok is days 1–5 and Chiang
            // Mai 9–17 in the fixture.
            let fixture = CheckTrip.snapshot()
            func at(day: Int, _ hour: Int = 12, from snapshot: TripSnapshot) -> TripStore {
                TripStore(storeKey: nil, snapshot: snapshot,
                          clock: { CheckTrip.date(day: day, hour: hour, start: fixture.start) },
                          ritual: SilentRitualScheduler())
            }
            let bangkok = at(day: 3, from: fixture)
            bangkok.setMeetingPoint(MeetingPoint(place: "Lumphini Park", detail: "by the lake",
                                                 localScript: "", setAt: bangkok.now))
            let phone = at(day: 12, from: bangkok.snapshot)
            phone.setMeetingPoint(MeetingPoint(place: "Tha Phae Gate", detail: "the coffee cart side",
                                               localScript: "", setAt: phone.now))
            let lists = phone.meetingPlacesByStop
            check("this stop's places come first",
                  lists.here.map(\.place) == ["Tha Phae Gate"], lists.here.map(\.place).joined(separator: ", "))
            check("and the rest of the trip after",
                  lists.earlier.contains { $0.place == "Lumphini Park" }
                      && !lists.earlier.contains { $0.place == "Tha Phae Gate" },
                  lists.earlier.map(\.place).joined(separator: ", "))
            let lumphini = phone.rememberedMeetingPlaces.first { $0.placeKey == "lumphini park" }
            check("each knows the stop it was agreed in",
                  lumphini.flatMap(phone.meetingPlaceStop)?.primaryPlace == "Bangkok")

            // The other phone, before anybody forgot anything.
            let other = at(day: 12, from: phone.snapshot)

            check("tonight's point can't be forgotten",
                  !phone.canForgetMeetingPlace(phone.meeting) && !phone.forgetMeetingPlace(phone.meeting))
            let lumphiniPoint = lumphini ?? MeetingPoint(place: "Lumphini Park", detail: "",
                                                         localScript: "", setAt: .distantPast)
            check("an earlier one can", phone.forgetMeetingPlace(lumphiniPoint))
            check("and it leaves the picker",
                  !phone.rememberedMeetingPlaces.contains { $0.placeKey == "lumphini park" }
                      && !phone.meetingPlacesByStop.earlier.contains { $0.placeKey == "lumphini park" })
            check("and the book", !phone.bookMeetingPlaces.contains { $0.placeKey == "lumphini park" })
            check("as a tombstone, not a removal",
                  phone.meetingPlaces.contains { $0.placeKey == "lumphini park" })

            // The history unions, so the other phone's copy of the place must
            // not bring it back.
            let merged = SyncMerge.merge(local: other.payload, remote: phone.payload, as: .two).payload
            check("the forget reaches the other phone",
                  !merged.meetingPlaces.remembered(despite: merged.forgottenMeetingPlaces)
                      .contains { $0.placeKey == "lumphini park" })
            let back = SyncMerge.merge(local: phone.payload, remote: other.payload, as: .one).payload
            check("and the other phone's history doesn't undo it",
                  !back.meetingPlaces.remembered(despite: back.forgottenMeetingPlaces)
                      .contains { $0.placeKey == "lumphini park" })
            var older = phone.forgottenMeetingPlaces
            older = older.forgetting("lumphini park", at: .distantPast)
            check("two forgets keep the later",
                  older == phone.forgottenMeetingPlaces
                      && ForgottenPlaces().merged(with: phone.forgottenMeetingPlaces) == phone.forgottenMeetingPlaces)

            // Moving the dates moves the forget with the history.
            let moved = at(day: 12, from: phone.snapshot)
            moved.setStart(Calendar.trip.date(byAdding: .day, value: 3, to: moved.start) ?? moved.start)
            check("moving the dates keeps it forgotten",
                  !moved.rememberedMeetingPlaces.contains { $0.placeKey == "lumphini park" })

            // Agreeing it again brings it back: the newer `setAt` outranks
            // the forget, so nothing has to clear it.
            let later = at(day: 14, from: phone.snapshot)
            later.setMeetingPoint(lumphiniPoint)
            check("choosing it again brings it back",
                  later.rememberedMeetingPlaces.contains { $0.placeKey == "lumphini park" })

            let home = at(day: 12, from: phone.snapshot)
            home.participant = .writer
            check("home forgets nothing",
                  !home.forgetMeetingPlace(home.meetingPlaces.first { $0.placeKey == "tha phae gate" } ?? home.meeting))

            // Absent on older saves and older phones: forgot nothing.
            let encoded = (try? JSONEncoder().encode(phone.snapshot)) ?? Data()
            if var json = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] {
                json.removeValue(forKey: "forgottenMeetingPlaces")
                let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
                check("a trip saved before forgetting still opens, forgetting nothing",
                      TripSnapshot.decode(data)?.forgottenMeetingPlaces.isEmpty == true)
            }
            check("the forget survives a round-trip",
                  TripSnapshot.decode(encoded)?.forgottenMeetingPlaces == phone.forgottenMeetingPlaces)
            let wire = (try? JSONEncoder().encode(phone.payload)) ?? Data()
            if var json = try? JSONSerialization.jsonObject(with: wire) as? [String: Any] {
                json.removeValue(forKey: "forgottenMeetingPlaces")
                let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
                let old = try? JSONDecoder().decode(SyncPayload.self, from: data)
                check("an older phone's payload has no opinion",
                      old?.forgottenMeetingPlaces.isEmpty == true)
                if let old {
                    let kept = SyncMerge.merge(local: phone.payload, remote: old, as: .one).payload
                    check("and takes no forget away", kept.forgottenMeetingPlaces == phone.forgottenMeetingPlaces)
                }
            }
        }

        print("— a position is only as good as its age —")
        do {
            // The composer and `arrive(at:)` read the last fix raw, so a stamp
            // — whose position syncs and never changes again — could be pinned
            // to where the phone was three hours and a town ago.
            let fixture = CheckTrip.snapshot()
            let noon = CheckTrip.date(day: 12, hour: 12, start: fixture.start)
            func fix(minutesAgo: Double) -> CLLocation {
                CLLocation(coordinate: CLLocationCoordinate2D(latitude: 19.91, longitude: 99.84),
                           altitude: 0, horizontalAccuracy: 30, verticalAccuracy: -1,
                           timestamp: noon.addingTimeInterval(-minutesAgo * 60))
            }
            check("fourteen minutes is fresh",
                  LocationService.isFresh(fix(minutesAgo: 14), at: noon))
            check("sixteen is not", !LocationService.isFresh(fix(minutesAgo: 16), at: noon))

            func arriving(with location: CLLocation) -> (TripStore, Stamp?) {
                let store = TripStore(storeKey: nil, snapshot: fixture, clock: { noon },
                                      ritual: SilentRitualScheduler())
                guard let next = store.nextStamp,
                      let index = store.stamps.firstIndex(where: { $0.id == next.id }) else { return (store, nil) }
                // A typed waypoint: no position until somebody stands in it.
                store.stamps[index].latitude = 0
                store.stamps[index].longitude = 0
                store.location.record(location)
                store.arrive(at: store.stamps[index])
                return (store, store.stamps.first { $0.id == next.id })
            }
            let (stale, staleStamp) = arriving(with: fix(minutesAgo: 180))
            check("a three-hour-old fix is no position",
                  stale.location.freshFix(at: stale.now) == nil)
            check("so the stamp is earned and left without one",
                  staleStamp?.earned == true && staleStamp?.hasLocation == false)
            let (_, freshStamp) = arriving(with: fix(minutesAgo: 2))
            check("a fix from two minutes ago is where they're standing",
                  freshStamp?.earned == true && freshStamp?.hasLocation == true
                      && freshStamp?.latitude == 19.91)
        }

        print("— a page written after midnight —")
        do {
            // The composer filed to `dayNumber`, read when Done was tapped: a
            // page started at 23:55 and saved at 00:05, or opened from the
            // reminder at 00:30, was tomorrow's.
            let fixture = CheckTrip.snapshot()
            func at(day: Int, _ hour: Int, _ minute: Int = 0) -> TripStore {
                TripStore(storeKey: nil, snapshot: fixture,
                          clock: { CheckTrip.date(day: day, hour: hour, minute: minute, start: fixture.start) },
                          ritual: SilentRitualScheduler())
            }
            let late = at(day: 12, 23, 55)
            check("five to midnight, tonight is today",
                  late.nightDay == 12 && !late.isWritingLastNight, "\(late.nightDay.map(String.init) ?? "nil")")
            let small = at(day: 13, 0, 30)
            check("half past midnight, tonight is last night",
                  small.dayNumber == 13 && small.nightDay == 12 && small.isWritingLastNight,
                  "\(small.nightDay.map(String.init) ?? "nil")")
            check("and the hour the reminder's clock uses is the same one",
                  at(day: 13, 4, 59).nightDay == 12 && at(day: 13, 5).nightDay == 13)
            check("the small hours of day 1 are no night of the trip",
                  at(day: 1, 0, 30).nightDay == nil && at(day: 1, 0, 30).tonightsEntry == nil)
            check("last night isn't missed while it is still tonight",
                  small.missedNights == late.missedNights, "\(small.missedNights) vs \(late.missedNights)")

            small.save(entry: JournalEntry(dayNumber: small.nightDay ?? 0,
                                           date: small.date(forDay: 12),
                                           city: small.cityStamp(forDay: 12), line: "Late one",
                                           tags: [], hasPhoto: false, author: small.role))
            check("a page saved then is last night's",
                  small.tonightsEntry?.dayNumber == 12 && small.tonightsEntry?.line == "Late one")
            check("and nothing was filed under the new day",
                  !small.myEntries.contains { $0.dayNumber == 13 })
        }

        print("— a page not finished yet —")
        do {
            // The composer kept tonight's page in view state, so a phone that
            // died took the evening's line with it.
            let fixture = CheckTrip.snapshot()
            let library = TripLibrary(key: "dithoi.library.checks-drafts")
            library.erase()
            var clock = CheckTrip.date(day: 12, hour: 22, start: fixture.start)
            func open(_ snapshot: TripSnapshot, key: String? = nil) -> TripStore {
                TripStore(storeKey: key, snapshot: snapshot, clock: { clock },
                          ritual: SilentRitualScheduler(), library: library)
            }
            func page(_ day: Int, _ line: String, in phone: TripStore) -> JournalEntry {
                JournalEntry(dayNumber: day, date: phone.date(forDay: day), city: phone.cityStamp(forDay: day),
                             line: line, tags: [], hasPhoto: false, author: phone.role)
            }

            let key = "dithoi.trip.checks-drafts"
            let phone = open(fixture, key: key)
            phone.deleteEntry(day: 12)
            let nights = phone.nightsWritten
            let missed = phone.missedNights
            check("a page nobody has touched is no draft", {
                phone.keepDraft(phone.untouchedPage(forDay: 12))
                return phone.pageDraft(forDay: 12) == nil && phone.draftNote(forDay: 12) == nil
            }())

            var draft = phone.untouchedPage(forDay: 12)
            draft.line = "The ferry was late and "
            draft.photoID = "draft-photo"
            draft.extraPhotoIDs = ["draft-extra"]
            let moment = UUID()
            draft.borrowed = [moment: "draft-extra"]
            phone.keepDraft(draft)
            let stored = await phone.flushAndWait()
            if stored, case .trip(let onDisk) = TripSnapshot.stored(key: key) {
                let back = open(onDisk).pageDraft(forDay: 12)
                check("a page half-written is there after a relaunch, as it was left",
                      back == draft && back?.borrowed[moment] == "draft-extra", "\(String(describing: back))")
            } else {
                check("a page half-written is there after a relaunch, as it was left", false, "nothing on disk")
            }
            Storage.forget(key)

            check("it isn't a page: not in the book, not written, still missed later",
                  phone.nightsWritten == nights && phone.tonightsEntry == nil && phone.missedNights == missed
                      && phone.bookPlan == phone.freshBookPlan())
            check("the rows say so, in its own words",
                  phone.draftNote(forDay: 12) == "not finished"
                      && phone.draftTitle(forDay: 12) == "The ferry was late and")
            check("the prune keeps its photographs",
                  phone.referencedPhotoIDs.isSuperset(of: ["draft-photo", "draft-extra"]))
            let sent = (try? JSONEncoder().encode(phone.payload)).flatMap { String(data: $0, encoding: .utf8) }
            check("and none of it is sent to the other phone",
                  sent.map { !$0.contains("ferry") && !$0.contains("draft-photo") } == true)

            draft.line = "The ferry was late and nobody minded"
            phone.keepDraft(draft)
            check("a night has one draft, the last one",
                  phone.pageDrafts.count == 1 && phone.pageDraft(forDay: 12)?.line == draft.line)
            var publishes = 0
            let watching = phone.objectWillChange.sink { publishes += 1 }
            phone.keepDraft(draft)
            check("keeping the same thing again redraws nothing", publishes == 0, "\(publishes)")
            watching.cancel()

            phone.save(entry: page(12, "The ferry was late.", in: phone))
            check("saving the page ends the draft",
                  phone.pageDraft(forDay: 12) == nil && phone.tonightsEntry?.line == "The ferry was late.")

            // Changes to a page that is already in the book.
            var change = phone.untouchedPage(forDay: 12)
            check("a saved page opens as it was saved", change.line == "The ferry was late.")
            change.line += "  "
            phone.keepDraft(change)
            check("a trailing space isn't a change", phone.pageDraft(forDay: 12) == nil)
            change.line = "The ferry never came."
            phone.keepDraft(change)
            check("changes wait beside the page, and the book keeps the saved one",
                  phone.draftNote(forDay: 12) == "changes not saved"
                      && phone.tonightsEntry?.line == "The ferry was late.")
            check("and the print file says which it has",
                  phone.draftsLeftOutLine == "Day 12 has changes that aren't saved, so the book has it as it was.",
                  phone.draftsLeftOutLine ?? "nil")
            phone.keepDraft(phone.untouchedPage(forDay: 12))
            check("changed back by hand, there is nothing waiting", phone.pageDraft(forDay: 12) == nil)
            phone.keepDraft(change)
            phone.discardDraft(forDay: 12)
            check("thrown away, the saved page stands",
                  phone.pageDraft(forDay: 12) == nil && phone.tonightsEntry?.line == "The ferry was late.")
            phone.keepDraft(change)
            phone.deleteEntry(day: 12)
            check("taking the page out takes its changes too",
                  phone.pageDraft(forDay: 12) == nil && phone.tonightsEntry == nil)

            // Two nights waiting, and what the book says about them.
            for day in [10, 11, 12] {
                phone.deleteEntry(day: day)
                phone.keepDraft(PageDraft(dayNumber: day, author: phone.role, line: "Half"))
            }
            check("each night waiting is named",
                  phone.draftsLeftOutLine == "Days 10, 11 and 12 aren't finished, so they aren't in the book.",
                  phone.draftsLeftOutLine ?? "nil")
            phone.keepDraft(PageDraft(dayNumber: 13, author: phone.role, line: "Tomorrow"))
            check("a night that hasn't begun can't be started", phone.pageDraft(forDay: 13) == nil)
            phone.keepDraft(PageDraft(dayNumber: 9, author: phone.role.other, line: "Not mine"))
            check("nor can the other traveller's", !phone.pageDrafts.contains { $0.author != phone.role })

            // Moving the trip moves nothing here: a draft has no date.
            let before = phone.pageDrafts
            phone.setStart(phone.date(forDay: 0))
            check("moving the start leaves the drafts on their nights", phone.pageDrafts == before)
            phone.setStart(phone.date(forDay: 2))

            // The observer writes no pages.
            let home = open(fixture)
            home.becomeObserver()
            home.keepDraft(PageDraft(dayNumber: 12, author: home.role, line: "From home"))
            check("the observer keeps no draft", home.pageDrafts.isEmpty)

            var waiting = PageDraft(dayNumber: 12, author: phone.role, line: "Half")
            waiting.photoID = "shelved-draft"
            phone.keepDraft(waiting)
            phone.closeTrip()
            waiting.line = "More"
            phone.keepDraft(waiting)
            check("a closed trip takes no more", phone.pageDraft(forDay: 12)?.line == "Half")
            phone.beginNextTrip()
            check("the next trip starts with none, and the shelved one keeps its photograph",
                  phone.pageDrafts.isEmpty && phone.referencedPhotoIDs.contains("shelved-draft"))
            library.erase()

            let emptied = open(fixture)
            emptied.keepDraft(PageDraft(dayNumber: 12, author: emptied.role, line: "Half a line, kept"))
            let had = !emptied.pageDrafts.isEmpty
            emptied.resetTrip()
            check("emptying the trip empties them", had && emptied.pageDrafts.isEmpty)
        }

        print("— what the Book tab says —")
        do {
            // "The book skips them", and the book prints "Day 13 · no page".
            let fixture = CheckTrip.snapshot()
            func at(day: Int, _ hour: Int = 20, writing days: [Int], books: Bool = true) -> TripStore {
                let store = TripStore(storeKey: nil, snapshot: fixture,
                                      clock: { CheckTrip.date(day: day, hour: hour, start: fixture.start) },
                                      ritual: SilentRitualScheduler())
                store.journal = days.map {
                    JournalEntry(dayNumber: $0, date: store.date(forDay: $0), city: "", line: "x",
                                 tags: [], hasPhoto: false, author: store.role)
                }
                store.features.printedBooks = books
                return store
            }
            let last = fixture.dayCount
            let on = at(day: 12, writing: [1, 2, 5])
            check("a missed night is a line in the book, and the tab says so",
                  on.missedNightsLine == "You've missed 8 nights. Nobody minds; the book marks each gap with one small line."
                      && on.bookPlan.skippedDays == 2, on.missedNightsLine)
            check("with no book it promises nothing about one",
                  at(day: 12, writing: [1], books: false).missedNightsLine == "You've missed 10 nights. Nobody minds."
                      && !at(day: 12, writing: [1], books: false).backfillReassurance.contains("book"))
            check("the headline counts while there are days to count",
                  on.bookHeadline == "Twelve days in" && at(day: 1, writing: []).bookHeadline == "One day in")
            check("the last night is still being written after midnight",
                  !at(day: last, 23, writing: []).isTripWritten && !at(day: last + 1, 1, writing: []).isTripWritten
                      && at(day: last + 1, 5, writing: []).isTripWritten)
            let over = at(day: last + 9, writing: Array(1...last))
            check("and then it is the whole trip",
                  over.bookHeadline == "The whole trip" && over.missedNightsLine == "Not one night missed.",
                  "\(over.bookHeadline) / \(over.missedNightsLine)")
            // Nights missed at the end have no page after them to carry a line.
            let early = at(day: last + 9, writing: Array(1...(last - 3)))
            check("nights missed at the very end promise no line",
                  early.bookPlan.skippedDays == 0
                      && early.missedNightsLine == "You missed 3 nights. Nobody minds.",
                  early.missedNightsLine)
            check("the sharing screen doesn't promise the books will meet",
                  on.whatTravels.first { $0.title == "Your pages" }?.detail == "Yours alone. Each of you has your own book.")
        }

        print("— money spent before the trip —")
        do {
            // €1,240 of flights put a trip "nine days behind the burn" on day 1
            // and kept it behind for weeks; before departure Money said
            // "Day 1 of 61" a fortnight early and judged the bookings.
            let fixture = CheckTrip.snapshot()
            func at(day: Int, budget: Double = 8_000, flights: Double = 1_240) -> TripStore {
                let store = TripStore(storeKey: nil, snapshot: fixture,
                                      clock: { CheckTrip.date(day: day, hour: 12, start: fixture.start) },
                                      ritual: SilentRitualScheduler())
                store.expenses.removeAll()
                store.budget = budget
                if flights > 0 {
                    store.add(Expense(date: CheckTrip.date(day: -20, hour: 10, start: fixture.start),
                                      amount: flights, currency: store.homeCurrency, payer: .one,
                                      split: .evenly, note: "Flights", country: ""))
                }
                return store
            }
            func spend(_ store: TripStore, _ euros: Double) {
                store.add(Expense(date: store.now, amount: euros, currency: store.homeCurrency, payer: .one,
                                  split: .evenly, note: "on the trip", country: "Thailand"))
            }

            let waiting = at(day: -11)
            check("twelve days out, the flights are before departure",
                  waiting.spentBeforeDepartureHome == 1_240 && waiting.spentOnTripHome == 0)
            check("and the headline still counts them",
                  waiting.moneyHeadline == "\(waiting.homeTextRounded(1_240)) of \(waiting.homeTextRounded(8_000))",
                  waiting.moneyHeadline)
            check("a day is worth what the bookings leave",
                  abs(waiting.pacePerDay - 6_760.0 / 61) < 0.001, "\(waiting.pacePerDay)")
            check("before departure the line counts down, with no verdict",
                  waiting.burnLine == "Not yet · 12 days to go. \(waiting.homeTextRounded(1_240)) booked before you leave, so \(waiting.homeTextRounded(6_760.0 / 61)) a day once you're there.",
                  waiting.burnLine)
            let nothingBooked = at(day: -11, flights: 0)
            check("with nothing booked it says what a day is worth",
                  nothingBooked.burnLine == "Not yet · 12 days to go. \(nothingBooked.homeTextRounded(8_000.0 / 61)) a day once you're there.",
                  nothingBooked.burnLine)
            let unbudgetedEarly = at(day: -11, budget: 0)
            check("and with no budget only what was booked",
                  unbudgetedEarly.burnLine == "Not yet · 12 days to go. \(unbudgetedEarly.homeTextRounded(1_240)) booked before you leave.",
                  unbudgetedEarly.burnLine)
            check("the day before is one day to go",
                  at(day: 0).burnLine.hasPrefix("Not yet · 1 day to go."), at(day: 0).burnLine)

            let first = at(day: 1)
            check("on day 1 the bookings are not a debt to the pace",
                  first.paceDaysAhead >= 0 && !first.burnLine.contains("behind"), first.burnLine)
            spend(first, 120)
            check("and a day is judged against what is left after them",
                  first.paceNote?.hasSuffix(" · over pace") == true, first.paceNote ?? "nil")
            check("the expense sheet prices against the same day",
                  first.budgetComparison(forHome: 55)?.contains(first.homeTextRounded(first.pacePerDay)) == true,
                  first.budgetComparison(forHome: 55) ?? "nil")

            let unbudgeted = at(day: 1, budget: 0)
            spend(unbudgeted, 100)
            check("with no budget, a day so far is the trip's own spending",
                  unbudgeted.burnLine == "Day 1 of \(unbudgeted.dayCount) · \(unbudgeted.homeTextRounded(100)) a day so far.",
                  unbudgeted.burnLine)

            let spentOut = at(day: 3, budget: 1_000)
            check("bookings past the budget are said once, not as days behind",
                  spentOut.bookingsUsedTheBudget && spentOut.paceDaysAhead == 0
                      && spentOut.burnLine.hasSuffix("what you booked before leaving used the whole budget."),
                  spentOut.burnLine)
            check("and there is no day's worth to be a share of",
                  spentOut.budgetComparison(forHome: 20) == nil)
            check("before departure too",
                  at(day: -3, budget: 1_000).burnLine.hasSuffix("What you've booked already uses the whole budget."),
                  at(day: -3, budget: 1_000).burnLine)

            // `String(format: "%.1f")` sat in the store, past `Formatting`.
            let priced = at(day: 1, flights: 0)
            check("a share of days goes through Formatting.decimal",
                  priced.budgetComparison(forHome: priced.pacePerDay * 2.5)
                      == "That's 2.5 days of budget, at \(priced.homeTextRounded(priced.pacePerDay)) a day.",
                  priced.budgetComparison(forHome: priced.pacePerDay * 2.5) ?? "nil")
        }

        print("— the forecast for the last country —")
        do {
            // It was worked out in `MoneyView`, where no check could see it.
            let fixture = CheckTrip.snapshot()
            func at(day: Int, budget: Double = 8_000, perDay: Double) -> TripStore {
                let store = TripStore(storeKey: nil, snapshot: fixture,
                                      clock: { CheckTrip.date(day: day, hour: 12, start: fixture.start) },
                                      ritual: SilentRitualScheduler())
                store.expenses.removeAll()
                store.budget = budget
                if perDay > 0, day >= 1 {
                    for spent in 1...day {
                        store.add(Expense(date: CheckTrip.date(day: spent, hour: 12, start: fixture.start),
                                          amount: perDay, currency: store.homeCurrency, payer: .one,
                                          split: .evenly, note: "on the trip", country: ""))
                    }
                }
                return store
            }
            // The fixture is a packed trip; a missing last leg is a broken fixture.
            let last = at(day: 1, perDay: 0).legs.last!
            let day = 10
            let daysUntil = Double(last.startDay - day)
            check("the fixture's last country is still ahead on day \(day)", daysUntil > 0, "\(last.startDay)")

            check("no budget, no forecast", at(day: day, budget: 0, perDay: 50).moneyForecast == nil)
            check("nothing spent on the trip, no forecast", at(day: day, perDay: 0).moneyForecast == nil)
            check("before departure, no forecast", at(day: -5, perDay: 0).moneyForecast == nil)
            check("in the last country already, no forecast",
                  at(day: last.startDay, perDay: 20).moneyForecast == nil)

            let frugal = at(day: day, perDay: 10)
            check("a slow burn covers it",
                  frugal.moneyForecast?.title == "\(last.country) is covered"
                      && frugal.moneyForecast?.body.hasSuffix(
                          "/day, more than the budget's \(frugal.homeTextRounded(frugal.pacePerDay)) a day.") == true,
                  "\(String(describing: frugal.moneyForecast))")

            // A burn that lands with half a day's worth a night.
            let pace = at(day: day, perDay: 0).pacePerDay
            let tightBurn = (8_000 - pace * Double(max(last.nights, 1)) / 2) / (Double(day) + daysUntil)
            let tight = at(day: day, perDay: tightBurn)
            check("a burn that leaves under a day's worth is tight",
                  tight.moneyForecast?.title == "\(last.country) will be tight"
                      && tight.moneyForecast?.body.hasSuffix(
                          "/day, less than the budget's \(tight.homeTextRounded(tight.pacePerDay)) a day.") == true,
                  "\(String(describing: tight.moneyForecast))")

            // The burn that leaves the last country exactly a day's worth a day,
            // and a hair either side of it: both figures print the same.
            let evenBurn = (8_000 - pace * Double(max(last.nights, 1))) / (Double(day) + daysUntil)
            for nudge in [-0.001, 0.001] {
                let even = at(day: day, perDay: evenBurn + nudge)
                let figure = even.homeTextRounded(even.pacePerDay)
                check("two figures that print the same are neither more nor less (\(nudge))",
                      even.moneyForecast?.title == "\(last.country) is covered"
                          && even.moneyForecast?.body.hasSuffix(
                              "That's \(figure)/day, right on the budget's \(figure) a day.") == true,
                      "\(String(describing: even.moneyForecast))")
            }

            let lavish = at(day: day, perDay: 700)
            check("a burn that spends it all first doesn't fit",
                  lavish.moneyForecast?.title == "\(last.country) doesn't fit"
                      && lavish.moneyForecast?.body.hasPrefix("At this rate the budget runs out before") == true
                      && lavish.moneyForecast?.body.contains("—") == false,
                  "\(String(describing: lavish.moneyForecast))")
        }

        print("— currencies the itinerary doesn't have —")
        do {
            let fixture = CheckTrip.snapshot()
            let store = TripStore(storeKey: nil, snapshot: fixture,
                                  clock: { CheckTrip.date(day: 10, hour: 12, start: fixture.start) },
                                  ritual: SilentRitualScheduler())
            store.expenses.removeAll()
            func spend(_ currency: Currency, day: Int, kind: ExpenseKind = .spend) -> Expense {
                let line = Expense(date: CheckTrip.date(day: day, hour: 9, start: fixture.start),
                                   amount: 12, currency: currency, payer: .one, split: .evenly,
                                   note: "Breakfast", country: "", kind: kind)
                store.add(line)
                return line
            }
            let planned = store.tripCurrencies + (store.tripCurrencies.contains(store.homeCurrency) ? [] : [store.homeCurrency])
            check("an empty ledger offers the itinerary's and home", store.expenseCurrencies == planned)

            _ = spend(.usd, day: 5)
            let layover = spend(.sgd, day: 2)
            _ = spend(.usd, day: 7)
            check("one already spent in keeps its chip, once, in the order they were first used",
                  store.expenseCurrencies == planned + [.sgd, .usd],
                  "\(store.expenseCurrencies.map(\.code))")
            _ = spend(planned[0], day: 3)
            check("and the itinerary's are never offered twice",
                  store.expenseCurrencies.filter { $0 == planned[0] }.count == 1)

            store.delete(layover.id)
            check("deleting the only line in it takes the chip away",
                  store.expenseCurrencies == planned + [.usd])
            _ = spend(.jpy, day: 8, kind: .transfer)
            check("paying each other back isn't spending", !store.expenseCurrencies.contains(.jpy))

            store.expenses.removeAll()
            store.homeCurrency = planned[0]
            check("a home currency on the itinerary is one chip",
                  store.expenseCurrencies == store.tripCurrencies)
        }

        print("— the Save button says what saving writes —")
        do {
            let fixture = CheckTrip.snapshot()
            for (payer, split, share) in [(Payer.one, Split.evenly, 0.5), (.two, .evenly, 0.5),
                                          (.one, .custom, 0.3), (.both, .evenly, 0.5), (.one, .mineOnly, 0.5)] {
                for nights in [1, 5] {
                    let store = TripStore(storeKey: nil, snapshot: fixture,
                                          clock: { CheckTrip.date(day: 3, hour: 12, start: fixture.start) },
                                          ritual: SilentRitualScheduler())
                    store.expenses.removeAll()
                    let line = Expense(date: store.now, amount: 900, currency: store.homeCurrency, payer: payer,
                                       split: split, note: "Guesthouse", country: "", customShare: share)
                    let owed = line.owed(nights: nights)
                    store.addRepeating(line, nights: nights)
                    // Against the balance the ledger reaches, not the same sum twice.
                    let said = owed.map { $0.by == .two ? $0.amount : -$0.amount } ?? 0
                    check("\(payer) paid, \(split) \(share), ×\(nights): the button and the balance agree",
                          near(said, store.netBalanceHome, 0.01), "\(said) vs \(store.netBalanceHome)")
                }
            }
            let stay = Expense(date: Date(), amount: 900, currency: .eur, payer: .one, split: .evenly,
                               note: "Guesthouse", country: "")
            check("five nights at €900 is €2,250 owed",
                  stay.owed(nights: 5)?.by == .two && stay.owed(nights: 5)?.amount == 2_250)
        }

        print("— only a stay repeats —")
        do {
            for category in SpendCategory.allCases {
                check("\(category.label): \(category == .stay ? "five nights are five" : "a number left on the stepper writes one line")",
                      category.nights(chosen: 5) == (category == .stay ? 5 : 1))
            }
            check("never fewer than one", SpendCategory.stay.nights(chosen: 0) == 1)
            check("a guesthouse is guessed as one, and a coffee isn't",
                  SpendCategory.inferred(from: "Guesthouse, Old Quarter").repeatsNightly
                      && !SpendCategory.inferred(from: "Coffee").repeatsNightly)
        }

        print("— \"not yet\" on the arrival nudge is for the day —")
        do {
            // It was `TodayView`'s `@State`, and the tabs were rebuilt on
            // every switch, so the nudge came back each time Today opened.
            let fixture = CheckTrip.snapshot()
            var today = 12
            let store = TripStore(storeKey: nil, snapshot: fixture,
                                  clock: { CheckTrip.date(day: today, hour: 12, start: fixture.start) },
                                  ritual: SilentRitualScheduler())
            let stamp = UUID()
            check("nothing is waved away to begin with", !store.isArrivalDeferred(at: stamp))
            store.deferArrival(at: stamp)
            check("\"not yet\" holds for the day", store.isArrivalDeferred(at: stamp))
            check("for that stop only", !store.isArrivalDeferred(at: UUID()))
            today = 13
            check("and tomorrow it is asked again", !store.isArrivalDeferred(at: stamp))
            let labels = Mirror(reflecting: store.snapshot).children.compactMap(\.label)
                + Mirror(reflecting: store.payload).children.compactMap(\.label)
            check("never written down, never sent", !labels.contains { $0.lowercased().contains("arrival") },
                  "\(labels)")
        }

        print("— helper lines go once they've been used —")
        do {
            let store = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                  ritual: SilentRitualScheduler())
            check("every hint shows on a new phone",
                  UsageHint.allCases.allSatisfy(store.showsHint))
            store.learned(.ledgerLine)
            check("a used one goes", !store.showsHint(.ledgerLine) && store.showsHint(.moment))
            check("and is written down", store.snapshot.hintsLearned == [.ledgerLine])

            let reopened = TripStore(storeKey: nil, snapshot: store.snapshot, ritual: SilentRitualScheduler())
            check("so it stays gone after a relaunch", !reopened.showsHint(.ledgerLine))

            if let data = try? JSONEncoder().encode(store.snapshot),
               var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                json["hintsLearned"] = nil
                let stripped = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
                check("a trip saved before it existed shows every hint",
                      TripSnapshot.decode(stripped)?.hintsLearned == [])
            }

            reopened.beginNextTrip(discarding: true)
            check("the next trip doesn't teach it again", !reopened.showsHint(.ledgerLine))
            reopened.resetTrip()
            check("a reset forgets it", reopened.showsHint(.ledgerLine))
        }

        print("— a location failure is an answer —")
        do {
            // `didFailWithError` was empty, so "Finding where you are…" on the
            // meeting point picker waited for ever.
            let location = LocationService()
            check("no failure to begin with", location.failures == 0 && !location.hasFailedSinceFix)
            location.fail(CLError(.locationUnknown))
            check("a one-shot that can't find the phone is a failure",
                  location.failures == 1 && location.hasFailedSinceFix)
            location.record(CLLocation(latitude: 18.79, longitude: 98.99))
            check("a fix after it clears it", !location.hasFailedSinceFix && location.failures == 1)
            location.start()
            location.fail(CLError(.locationUnknown))
            check("while tracking, \"still trying\" is not a failure",
                  location.failures == 1 && !location.hasFailedSinceFix)
            location.fail(CLError(.network))
            check("but anything else is", location.failures == 2 && location.hasFailedSinceFix)
            location.stop()
        }

        print("— letters on Today, before any has opened —")
        do {
            // A phone holding sealed letters and none opened drew no letter
            // card, no way into the letters, and lost "Today together" too —
            // the screen keyed the panel's absence on `lettersVisible` and the
            // way in on `newestOpenLetter`. The model half: the box is
            // visible, nothing has opened, and the tally says so in words.
            let box = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                ritual: SilentRitualScheduler())
            let sealed = box.start
            func letter(_ number: Int, hidden: Bool = false) -> Letter {
                Letter(number: number, title: "No. \(number)", writtenOn: sealed,
                       condition: .day(40 + number), hint: "", paragraphs: ["…"],
                       signature: "— me", sealedAt: sealed, secretCondition: hidden)
            }
            box.letters = [letter(1), letter(2), letter(3, hidden: true)]
            check("three sealed letters make a letterbox", box.lettersVisible)
            check("with none of them open", box.newestOpenLetter == nil)
            check("which the tally says without a nought",
                  box.letterTally == "3 sealed", box.letterTally ?? "nil")

            box.letters[0].openedOn = box.now
            check("one open, and the hidden one still counts as sealed",
                  box.letterTally == "1 open · 2 sealed", box.letterTally ?? "nil")

            box.letters[1].openedOn = box.now
            box.letters[2].openedOn = box.now
            check("all open drops the sealed clause",
                  box.letterTally == "3 open", box.letterTally ?? "nil")

            box.letters = []
            check("and no letters is no tally", box.letterTally == nil && !box.lettersVisible)
        }

        print("— the stop Today's panel opens —")
        do {
            // `todaySegment` is the lenient lookup B1's panel pushes to.
            // `contains(day:)` is half-open — `endDay` is the day they leave —
            // so the strict `currentSegment` answers nil on the last morning of
            // the trip, which is exactly when somebody opens the day to check
            // what time the flight is.
            let packed = CheckTrip.snapshot()
            func sitting(onDay day: Int) -> TripStore {
                TripStore(storeKey: nil, snapshot: packed,
                          clock: { Calendar.trip.date(byAdding: .day, value: day - 1,
                                                      to: packed.start)! },
                          ritual: SilentRitualScheduler())
            }

            let midTrip = sitting(onDay: 12)
            check("mid-trip it opens the stop they're standing in",
                  midTrip.todaySegment?.id == midTrip.currentSegment?.id
                      && midTrip.todaySegment?.primaryPlace == "Chiang Mai",
                  midTrip.todaySegment?.title ?? "nil")

            let lastMorning = sitting(onDay: 61)
            check("on the last morning the strict lookup gives up",
                  lastMorning.currentSegment == nil)
            check("and the panel still opens the last stop",
                  lastMorning.todaySegment?.primaryPlace == "Jeju",
                  lastMorning.todaySegment?.title ?? "nil")
            check("which is the answer the city was already giving",
                  lastMorning.todaySegment?.primaryPlace == lastMorning.currentCity)

            // Nowhere in the trip at all — which is every trip, until somebody
            // types one in. Nil, and B1 draws the itinerary rather than pushing
            // to a day that has no stop behind it.
            var emptied = packed
            emptied.itinerary = ItineraryDocument(legs: [])
            let nowhere = TripStore(storeKey: nil, snapshot: emptied,
                                    ritual: SilentRitualScheduler())
            check("with nowhere in the trip there is no stop to open",
                  nowhere.todaySegment == nil && nowhere.currentSegment == nil)
            check("and the city says so too", nowhere.currentCity == "—",
                  nowhere.currentCity)
        }

        print("— and what it is never told —")
        do {
            // Same trick as the sealed-letter check above, one channel over.
            // `SyncPayload` keeps its promise by not having the fields; so does
            // this, and here is the proof.
            let fields = Mirror(reflecting: WidgetSnapshot.placeholder).children
            let labels = fields.compactMap(\.label)
            let forbidden = ["letter", "journal", "entry", "note", "photo",
                             "document", "passport", "message", "body", "text", "title"]
            check("the widget's snapshot has no field for anything private",
                  !labels.contains { label in
                      forbidden.contains { label.lowercased().contains($0) }
                  }, "\(labels)")

            // The structural half, and the stronger one: a value with no
            // collection in it cannot carry a journal however anybody later
            // decides to name a field.
            let allowed: [Any.Type] = [Int.self, String.self, Bool.self, Double.self,
                                       Date.self, WidgetSnapshot.Phase.self,
                                       Optional<String>.self, Optional<Int>.self]
            let strays = fields.filter { child in
                !allowed.contains { $0 == type(of: child.value) }
            }
            check("and carries nothing but scalars, so it never could",
                  strays.isEmpty,
                  "\(strays.compactMap(\.label))")

            // The group container is addressed like the letter box: one key,
            // and the trip is not in it. This is what catches somebody later
            // "tidying" the trip blob into the shared suite because the widget
            // would find it convenient.
            let shared = Storage.shared
            check("the app and the widget do not share a suite",
                  shared !== Storage.defaults)
            let ours = (shared?.dictionaryRepresentation().keys ?? [:].keys)
                .filter { $0.hasPrefix("dithoi.") }
                .sorted()
            check("and the group holds exactly one key",
                  ours == [AppGroup.snapshotKey], "\(ours)")
        }

        print("— a waypoint knows its stop —")
        do {
            let phone = TripStore(storeKey: nil, snapshot: store.snapshot,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-joins"))

            // Nine of the eleven name exactly one stop and are named by exactly
            // one stamp, so they join on the way in.
            let joined = phone.stamps.live.filter { $0.segmentID != nil }
            check("the waypoints that can name their stop do",
                  joined.count == 9, "\(joined.count) of \(phone.stamps.live.count)")

            // And two of them cannot. "Ayutthaya · Pai" is one stop holding two
            // waypoints, so claiming it for either would be a guess — the kind
            // that had to be made destructively, once, at decode time, if the
            // waypoint had been moved inside the segment instead. Here it is
            // simply declined, and the string match carries on until somebody
            // says which is which in the editor.
            let ambiguous = phone.stamps.live.filter { ["AYU", "PAI"].contains($0.code) }
            check("and the pair that share one stop are left alone",
                  ambiguous.count == 2 && ambiguous.allSatisfy { $0.segmentID == nil },
                  "\(ambiguous.map { "\($0.code):\($0.segmentID == nil ? "—" : "joined")" })")
            check("but they still resolve, the way they always did",
                  ambiguous.allSatisfy { phone.segment(for: $0)?.title == "Ayutthaya · Pai" },
                  "\(ambiguous.compactMap { phone.segment(for: $0)?.title })")

            // Running it again changes nothing, which is what lets it run on
            // every launch and after every merge.
            let before = phone.stamps.map(\.segmentID)
            let stamped = phone.stamps.map(\.updatedAt)
            phone.backfillWaypointJoins()
            check("joining twice joins nothing twice",
                  phone.stamps.map(\.segmentID) == before)
            check("and is not an edit anybody made",
                  phone.stamps.map(\.updatedAt) == stamped)

            // A stop that was merged away leaves a waypoint pointing at
            // nothing. That is legal at rest: it falls back to the name and
            // keeps drawing, the way an orphaned page still prints.
            if let index = phone.stamps.firstIndex(where: { $0.code == "CNX" }) {
                phone.stamps[index].segmentID = UUID()
                check("a waypoint whose stop is gone still finds one by name",
                      phone.segment(for: phone.stamps[index])?.title == "Chiang Mai · Songkran",
                      "\(phone.segment(for: phone.stamps[index])?.title ?? "—")")
            } else {
                check("there was a Chiang Mai waypoint", false)
            }

            // The id wins over the name when both would answer — which is the
            // whole point, and the half a substring match got wrong.
            if let bangkok = phone.stamps.live.first(where: { $0.code == "BKK" }),
               let seoul = phone.itinerary.allSegments.first(where: { $0.title == "Seoul" }) {
                var moved = bangkok
                moved.segmentID = seoul.id
                check("a waypoint that names its stop is not second-guessed by its city",
                      phone.segment(for: moved)?.title == "Seoul",
                      "\(phone.segment(for: moved)?.title ?? "—")")
            } else {
                check("there was a Bangkok waypoint and a Seoul stop", false)
            }
        }

        print("— a waypoint's number comes from the plan —")
        do {
            let phone = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-reflow"))
            func numbers() -> [Int] { phone.orderedStamps.map(\.index) }
            func codes() -> [String] { phone.orderedStamps.map(\.code) }

            let count = phone.stamps.live.count
            check("the numbers run one to n with no gaps",
                  numbers() == Array(1...count), "\(numbers())")

            // Nothing has moved, so nothing should have been renumbered — an
            // un-joined trip has to sort exactly the way it always did.
            phone.reflowWaypoints()
            check("a plan nobody touched renumbers nothing",
                  codes() == ["BKK", "AYU", "PAI", "CNX", "CEI", "HAN", "HOI", "SGN", "SEL", "PUS", "CJU"],
                  "\(codes())")

            // Move the last stop of Vietnam to the front of it. Sài Gòn has to
            // come with it, because the number follows the plan.
            let vietnam = phone.legs[1]
            let before = phone.stamps.first { $0.code == "SGN" }?.updatedAt
            phone.moveSegments(inLeg: vietnam.id, from: IndexSet(integer: 2), to: 0)
            check("moving a stop renumbers the waypoints",
                  codes().firstIndex(of: "SGN") == codes().firstIndex(of: "CEI").map { $0 + 1 },
                  "\(codes())")
            check("and the numbers still run one to n",
                  numbers() == Array(1...count), "\(numbers())")
            check("and renumbering is an edit, so the other phone keeps it",
                  phone.stamps.first { $0.code == "SGN" }?.updatedAt != before)

            // Earned stamps don't follow the plan: they are where somebody has
            // already been. Dragging Chiang Rai ahead of them reorders what is
            // still to come, never what happened.
            let thailand = phone.legs[0]
            phone.moveSegments(inLeg: thailand.id, from: IndexSet(integer: 3), to: 0)
            check("an earned stamp keeps its place when its stop is dragged behind another",
                  Array(codes().prefix(5)) == ["BKK", "AYU", "PAI", "CNX", "CEI"], "\(codes())")

            // Put them back, then remove a stop from the middle. The gap closes.
            phone.moveSegments(inLeg: thailand.id, from: IndexSet(integer: 0), to: 4)
            phone.moveSegments(inLeg: vietnam.id, from: IndexSet(integer: 0), to: 3)
            if let bangkok = phone.itinerary.allSegments.first(where: { $0.title == "Bangkok" }) {
                phone.removeSegment(bangkok.id)
                check("removing a stop closes the gap it left",
                      numbers() == Array(1...phone.stamps.live.count), "\(numbers())")
                check("and the waypoint it held is still there, on its name",
                      phone.orderedStamps.contains { $0.code == "BKK" },
                      "\(codes())")
            } else {
                check("there was a Bangkok stop", false)
            }
        }

        print("— what a waypoint costs to take away —")
        section: do {
            let phone = TripStore(storeKey: nil, snapshot: store.snapshot,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-waypoints"))

            // Earned is the one that is simply refused. It is a record of
            // somebody standing somewhere, and three other numbers are built
            // on it.
            guard let earned = phone.earnedStamps.first else {
                check("there was an earned waypoint", false)
                break section
            }
            check("an earned waypoint says why it can't be changed",
                  phone.waypointIsLocked(earned) != nil, "\(phone.waypointIsLocked(earned) ?? "nil")")
            check("and refuses to be removed", phone.removeWaypoint(earned.id) == false)
            check("and refuses to be re-coded",
                  phone.updateWaypoint(earned.id, code: "XXX") == false)
            check("and is still there afterwards",
                  phone.stamps.live.contains { $0.id == earned.id })

            // An unearned one a sealed letter names can go — but the cost is
            // said out loud first, with the number.
            guard let hoiAn = phone.stamps.live.first(where: { $0.code == "HOI" }) else {
                check("there was a Hội An waypoint", false)
                break section
            }
            let cost = phone.removalCost(ofWaypoint: hoiAn)
            check("removing one a sealed letter waits on names the letter",
                  cost?.contains("06") == true, "\(cost ?? "nothing said")")

            // And once it is gone, the letter has to *read* as stranded.
            // "Not earned yet" and "will never exist" were the same sentence
            // until the moment knew which waypoints the trip still had.
            check("it can be removed anyway", phone.removeWaypoint(hoiAn.id))
            let moment = phone.letterMoment
            check("and the condition then reads as dead, not as waiting",
                  LetterCondition.stamp("HOI").canStillFire(moment) == false,
                  "\(LetterCondition.stamp("HOI").deadReason(moment) ?? "still live")")
            check("and says the stamp is gone rather than that it passed",
                  LetterCondition.stamp("HOI").deadReason(moment) == "that stamp is gone",
                  "\(LetterCondition.stamp("HOI").deadReason(moment) ?? "nil")")
            if let waiting = phone.nextStamp {
                check("while one still on the trip is still waiting",
                      LetterCondition.stamp(waiting.code).canStillFire(moment),
                      "\(waiting.code)")
            } else {
                check("there was a waypoint still to earn", false)
            }

            // Codes are unique, and short enough for the circle they print in.
            guard let stop = phone.itinerary.allSegments.first(where: { $0.title == "Seoul" }) else {
                check("there was a Seoul stop", false)
                break section
            }
            check("a code already in use is refused",
                  phone.addWaypoint(code: "CEI", city: "Somewhere", arrivalNote: "",
                                    toSegment: stop.id) == nil)
            check("and one too long for the book's circle is too",
                  phone.addWaypoint(code: "TOOLONG", city: "Somewhere", arrivalNote: "",
                                    toSegment: stop.id) == nil)
            // A stop that names two places holds two stamps — "Ayutthaya · Pai"
            // is one, and every screen has to be able to reach both of them.
            // This was `first` once: the editor drew PAI under the stop it
            // shares with AYU, and AYU could not be opened, corrected or
            // removed anywhere in the app. Every check here passed anyway, because
            // both still resolved to a stop and both still sorted — which is all
            // they were asking. The screenshot is what noticed.
            guard let shared = phone.itinerary.allSegments.first(where: { $0.title == "Ayutthaya · Pai" }) else {
                check("there was a stop naming two places", false)
                break section
            }
            check("a stop naming two places shows both its stamps",
                  phone.waypoints(forSegment: shared.id).map(\.code) == ["AYU", "PAI"],
                  "\(phone.waypoints(forSegment: shared.id).map(\.code))")
            check("and every waypoint is reachable from the stop it belongs to",
                  Set(phone.itinerary.allSegments.flatMap { phone.waypoints(forSegment: $0.id) }.map(\.id))
                      == Set(phone.stamps.live.map(\.id)),
                  "\(phone.stamps.live.count) live")
            check("and a stop can be given another",
                  phone.addWaypoint(code: "ZZ", city: "Somewhere else", arrivalNote: "",
                                    toSegment: stop.id) != nil)

            // Both sheets that make a stop hand one back, so both can stamp it
            // where it is typed. `addLeg` returned nothing for a long time, and
            // on a blank trip the country sheet is the *only* way to make a
            // stop — so the first stop of every country was the one stop whose
            // stamp had to be added afterwards, from a different sheet.
            do {
                let typed = TripStore(storeKey: nil,
                                      ritual: SilentRitualScheduler(),
                                      library: TripLibrary(key: "dithoi.library.checks-first-stop"))
                let firstStop = typed.addLeg(country: "Portugal", currency: .eur,
                                             firstStop: "Lisbon", nights: 4)
                check("the country sheet's first stop comes back to its caller",
                      firstStop?.title == "Lisbon", "\(String(describing: firstStop?.title))")
                check("with the days it has after the reflow, not before",
                      firstStop?.startDay == typed.legs.first?.segments.first?.startDay &&
                      firstStop?.endDay == typed.legs.first?.segments.first?.endDay,
                      "\(String(describing: firstStop))")
                check("so it can be stamped in the same breath",
                      firstStop.flatMap {
                          typed.addWaypoint(code: "LIS", city: "Lisbon",
                                            arrivalNote: "You're standing in it.",
                                            toSegment: $0.id)
                      } != nil)
                check("and the stamp joins that stop by id, not by name",
                      firstStop.map { typed.waypoints(forSegment: $0.id).map(\.code) } == ["LIS"],
                      "\(typed.orderedStamps.map(\.code))")
                Storage.forget("dithoi.library.checks-first-stop")
            }

            // A new one on a stop with none, which is the whole point of the
            // half: a trip nobody packed can now have a trail.
            let blank = TripStore(storeKey: nil,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-waypoints-blank"))
            blank.addLeg(country: "Portugal", currency: .eur, firstStop: "Lisbon", nights: 4)
            blank.addSegment(title: "Porto", nights: 3,
                             toLeg: blank.legs.first?.id ?? UUID())
            check("a trip nobody packed starts with no trail at all",
                  blank.orderedStamps.isEmpty)
            for (code, city) in [("LIS", "Lisbon"), ("OPO", "Porto")] {
                guard let segment = blank.itinerary.allSegments.first(where: { $0.title == city }) else { continue }
                blank.addWaypoint(code: code, city: city, arrivalNote: "You're standing in it.",
                                  toSegment: segment.id)
            }
            check("and can be given one, a stop at a time",
                  blank.orderedStamps.map(\.code) == ["LIS", "OPO"],
                  "\(blank.orderedStamps.map(\.code))")
            check("numbered from the plan, not from the typing",
                  blank.orderedStamps.map(\.index) == [1, 2],
                  "\(blank.orderedStamps.map(\.index))")

            // Reorder the stops and the numbers follow.
            blank.moveSegments(inLeg: blank.legs[0].id, from: IndexSet(integer: 1), to: 0)
            check("and they follow the stops when those move",
                  blank.orderedStamps.map(\.code) == ["OPO", "LIS"],
                  "\(blank.orderedStamps.map(\.code))")

            // A waypoint typed rather than packed has no coordinate, so
            // standing in it is the only chance to record one.
            guard let next = blank.nextStamp else {
                check("there was a waypoint to earn", false)
                break section
            }
            check("a typed waypoint starts with no position", !next.hasLocation)
            blank.arrive(at: next)
            check("and earning it without a fix leaves it that way, rather than at zero-zero",
                  blank.earnedStamps.first?.hasLocation == false,
                  "\(blank.earnedStamps.first?.latitude ?? -1)")
        }

        print("— removing a stop takes its stamps —")
        section: do {
            let phone = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-stop-removal"))
            func codes() -> [String] { phone.orderedStamps.map(\.code) }
            func segment(_ title: String) -> Segment? {
                phone.itinerary.allSegments.first { $0.title == title }
            }

            // What the dialog says, before anything is taken.
            if let hoiAn = segment("Hội An · Đà Nẵng") {
                let summary = phone.removalSummary(ofSegments: [hoiAn.id])
                check("removing a stop names the stamp that goes with it",
                      summary.stamps.map(\.code) == ["HOI"], "\(summary.stamps.map(\.code))")
                check("and the sealed letter that will never open",
                      summary.letterCost?.contains("06") == true, summary.letterCost ?? "nothing said")
                check("and is not refused", summary.refusal == nil)
            } else {
                check("there was a Hội An stop", false)
            }
            if let chiangMai = segment("Chiang Mai · Songkran") {
                check("an earned stamp is not among what goes",
                      phone.removalSummary(ofSegments: [chiangMai.id]).stamps.isEmpty)
                check("but the days written in it are counted",
                      phone.removalSummary(ofSegments: [chiangMai.id]).planCount == 3,
                      "\(phone.removalSummary(ofSegments: [chiangMai.id]).planCount)")
            }

            // Chiang Rai holds CEI, which is next. Removing the stop used to
            // leave it next, on no stop, reachable from no editor.
            guard let chiangRai = segment("Chiang Rai") else {
                check("there was a Chiang Rai stop", false)
                break section
            }
            check("Chiang Rai's stamp is next before", phone.nextStamp?.code == "CEI")
            check("the stop can be removed", phone.removeSegment(chiangRai.id))
            check("and its unearned stamp goes with it",
                  !codes().contains("CEI") && phone.stamps.contains { $0.code == "CEI" && $0.isDeleted },
                  "\(codes())")
            check("so the next stop is the next one there is", phone.nextStamp?.code == "HAN",
                  phone.nextStamp?.code ?? "nil")
            check("and no stamp is left without a stop", phone.orphanedWaypoints.isEmpty)
            check("and the numbers still run one to n",
                  phone.orderedStamps.map(\.index) == Array(1...phone.orderedStamps.count))

            // An earned one stays, and stays where it was on the trail.
            if let chiangMai = segment("Chiang Mai · Songkran") {
                check("a stop with an earned stamp can be removed", phone.removeSegment(chiangMai.id))
                check("and the earned stamp stays where it was on the trail",
                      Array(codes().prefix(4)) == ["BKK", "AYU", "PAI", "CNX"], "\(codes())")
                check("and the days written in it go, as tombstones",
                      phone.plan(forDay: 12) == nil || phone.plan(forDay: 12)?.blurb.contains("moat") == false)
            }

            // With nothing stranded, the last stamp can be reached at last.
            for stamp in phone.orderedStamps where !stamp.earned { phone.arrive(at: stamp) }
            check("a letter sealed to the last stamp can open once the rest are earned",
                  phone.letterMoment.allStampsEarned)

            // Taking away the last stamps nobody has stood in would open that
            // letter on the spot, so a whole country can be refused.
            let refusing = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                     ritual: SilentRitualScheduler(),
                                     library: TripLibrary(key: "dithoi.library.checks-stop-refusal"))
            if refusing.legs.count == 3 {
                let vietnam = refusing.legs[1], korea = refusing.legs[2]
                check("a whole country can be removed", refusing.removeLeg(vietnam.id))
                check("and its stamps go with it",
                      !refusing.orderedStamps.contains { ["HAN", "HOI", "SGN"].contains($0.code) },
                      "\(refusing.orderedStamps.map(\.code))")
                if let rai = refusing.itinerary.allSegments.first(where: { $0.title == "Chiang Rai" }) {
                    refusing.removeSegment(rai.id)
                }
                let summary = refusing.removalSummary(ofSegments: korea.segments.map(\.id))
                check("removing the last stamps nobody has stood in is refused",
                      summary.refusal != nil && refusing.removeLeg(korea.id) == false)
                check("and refusing leaves the country where it was",
                      refusing.legs.contains { $0.id == korea.id })
                check("but one of its stops alone can still go",
                      korea.segments.first.map { refusing.removeSegment($0.id) } == true)
            } else {
                check("there were three countries", false)
            }

            // A merge can still strand one: the other phone removes the stop
            // while this one gives it a stamp.
            let merged = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                   ritual: SilentRitualScheduler(),
                                   library: TripLibrary(key: "dithoi.library.checks-stop-orphan"))
            if let busan = merged.itinerary.allSegments.first(where: { $0.title == "Busan" }),
               let seoul = merged.itinerary.allSegments.first(where: { $0.title == "Seoul" }),
               let gyeongju = merged.addWaypoint(code: "GYE", city: "Gyeongju", arrivalNote: "",
                                                  toSegment: busan.id) {
                merged.itinerary.removeSegment(busan.id)
                check("every stamp whose stop went in a merge is listed",
                      merged.orphanedWaypoints.map(\.code) == ["PUS", "GYE"],
                      "\(merged.orphanedWaypoints.map(\.code))")
                check("and can be put on a stop", merged.attachWaypoint(gyeongju.id, toSegment: seoul.id))
                check("after which it is reachable from that stop",
                      merged.waypoints(forSegment: seoul.id).map(\.code).contains("GYE")
                      && merged.orphanedWaypoints.map(\.code) == ["PUS"],
                      "\(merged.orphanedWaypoints.map(\.code))")
                if let earned = merged.earnedStamps.first {
                    check("an earned stamp can't be moved", !merged.attachWaypoint(earned.id, toSegment: seoul.id))
                }
            } else {
                check("there was a Busan stop to stamp", false)
            }

            // Removing a stop is a claim about the travellers' own trip.
            let home = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-stop-home"))
            home.participant = .writer
            if let seoul = home.itinerary.allSegments.first(where: { $0.title == "Seoul" }) {
                check("home cannot remove a stop",
                      !home.removeSegment(seoul.id) && home.itinerary.allSegments.contains { $0.id == seoul.id })
            }
            for key in ["dithoi.library.checks-stop-removal", "dithoi.library.checks-stop-refusal",
                        "dithoi.library.checks-stop-orphan", "dithoi.library.checks-stop-home"] {
                Storage.forget(key)
            }
        }

        print("— a day's plan goes where its stop goes —")
        section: do {
            let phone = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-plan-keys"))
            guard let chiangMai = phone.itinerary.allSegments.first(where: { $0.title == "Chiang Mai · Songkran" }),
                  let thailand = phone.legs.first else {
                check("there was a Chiang Mai stop", false)
                break section
            }
            let songkran = phone.plan(forDay: 12)
            check("a plan from the older build is filed under its stop",
                  songkran?.segmentID == chiangMai.id && songkran?.dayOfStop == 12 - chiangMai.startDay,
                  "\(String(describing: songkran?.dayOfStop))")

            // Drag Chiang Rai ahead of Chiang Mai. Day 12 is Chiang Rai's now,
            // and nothing was written there; Songkran went with Chiang Mai.
            phone.moveSegments(inLeg: thailand.id, from: IndexSet(integer: 3), to: 2)
            let movedMai = phone.itinerary.allSegments.first { $0.id == chiangMai.id }!
            check("dragging a stop takes its plans with it",
                  phone.plan(forDay: movedMai.startDay + 3)?.id == songkran?.id,
                  "day \(movedMai.startDay + 3)")
            check("and leaves nothing of them on the day it left", phone.plan(forDay: 12)?.id != songkran?.id)
            phone.moveSegments(inLeg: thailand.id, from: IndexSet(integer: 2), to: 4)

            // Shorten it past day 12's offset: the plan waits, and nothing is written.
            let stamped = phone.dayPlans.map(\.updatedAt)
            phone.setNights(3, forSegment: chiangMai.id)
            check("a stop shortened past a written day sets that plan aside",
                  phone.setAsidePlans(forSegment: chiangMai.id).map(\.dayOfStop) == [3, 4],
                  "\(phone.setAsidePlans(forSegment: chiangMai.id).map(\.dayOfStop))")
            check("and it doesn't draw on whatever day now has that number",
                  phone.plan(forDay: 12)?.id != songkran?.id)
            phone.setNights(8, forSegment: chiangMai.id)
            check("lengthening it brings the plan back", phone.plan(forDay: 12)?.id == songkran?.id)
            check("and none of that was an edit", phone.dayPlans.map(\.updatedAt) == stamped)

            // The newest of two records for one day, whichever way the merge
            // handed them back.
            var snapshot = CheckTrip.snapshot()
            let older = Date(timeIntervalSince1970: 1_000), newer = Date(timeIntervalSince1970: 2_000)
            snapshot.dayPlans += [
                DayPlan(dayNumber: 20, city: "Chiang Rai", blurb: "newer", items: [], updatedAt: newer),
                DayPlan(dayNumber: 20, city: "Chiang Rai", blurb: "older", items: [], updatedAt: older),
            ]
            let twice = TripStore(storeKey: nil, snapshot: snapshot,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-plan-twice"))
            check("two phones writing one day show the newer", twice.plan(forDay: 20)?.blurb == "newer",
                  twice.plan(forDay: 20)?.blurb ?? "nil")
            twice.setBlurb("edited", forDay: 20)
            check("and an edit lands on the one shown", twice.plan(forDay: 20)?.blurb == "edited"
                  && twice.dayPlans.filter { $0.blurb == "older" }.count == 1)

            // A day no stop covers is filed by its number, and once a stop
            // covers it, under the stop.
            let typed = TripStore(storeKey: nil, ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-plan-gap"))
            typed.setDayCount(10)
            typed.addLeg(country: "Portugal", currency: .eur, firstStop: "Lisbon", nights: 3)
            typed.setBlurb("Whatever turns up", forDay: 7)
            check("a day no stop covers is filed by its number",
                  typed.plan(forDay: 7)?.segmentID == nil && typed.plan(forDay: 7)?.blurb == "Whatever turns up")
            typed.addSegment(title: "Porto", nights: 5, toLeg: typed.legs[0].id)
            check("and under the stop that comes to cover it",
                  typed.plan(forDay: 7)?.segmentID == typed.itinerary.allSegments.last?.id
                  && typed.plan(forDay: 7)?.blurb == "Whatever turns up")

            // The new keys are optional on the wire.
            if let encoded = try? JSONEncoder().encode(songkran),
               var object = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] {
                object.removeValue(forKey: "segmentID")
                object.removeValue(forKey: "dayOfStop")
                let stripped = try? JSONDecoder().decode(DayPlan.self,
                                                         from: JSONSerialization.data(withJSONObject: object))
                check("a plan without the stop keys still decodes",
                      stripped?.segmentID == nil && stripped?.blurb == songkran?.blurb)
            } else {
                check("the plan encodes", false)
            }
            for key in ["dithoi.library.checks-plan-keys", "dithoi.library.checks-plan-twice",
                        "dithoi.library.checks-plan-gap"] {
                Storage.forget(key)
            }
        }

        print("— renaming a stop or a country —")
        section: do {
            let phone = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-renames"))
            guard let shared = phone.itinerary.allSegments.first(where: { $0.title == "Ayutthaya · Pai" }),
                  let thailand = phone.legs.first else {
                check("there was a stop naming two places", false)
                break section
            }
            // AYU and PAI find their stop by name, so a rename would have
            // stranded both.
            check("a renamed stop keeps the stamps it found by name",
                  phone.renameSegment(shared.id, title: "  The old capital ")
                  && phone.waypoints(forSegment: shared.id).map(\.code) == ["AYU", "PAI"],
                  "\(phone.waypoints(forSegment: shared.id).map(\.code))")
            check("trimmed", phone.itinerary.allSegments.contains { $0.title == "The old capital" })
            check("and the stamps keep the cities their letters are sealed to",
                  phone.stamps.live.filter { ["AYU", "PAI"].contains($0.code) }.map(\.city) == ["Ayutthaya", "Pai"])
            check("a blank title is refused", !phone.renameSegment(shared.id, title: "  "))

            let thaiLines = phone.expenses.filter { $0.country == "Thailand" }.count
            let otherLines = phone.expenses.filter { $0.country != "Thailand" }.map(\.id)
            check("there are lines spent in Thailand", thaiLines > 0, "\(thaiLines)")
            check("a country can be renamed", phone.renameLeg(thailand.id, country: "Siam"))
            check("and the lines spent there go with it",
                  phone.expenses.filter { $0.country == "Siam" }.count == thaiLines
                  && !phone.expenses.contains { $0.country == "Thailand" })
            check("and no other line moves",
                  phone.expenses.filter { $0.country != "Siam" }.map(\.id) == otherLines)

            // Entered twice: renaming the second visit leaves the first's lines.
            phone.renameLeg(thailand.id, country: "Thailand")
            phone.addLeg(country: "Thailand", currency: .thb, firstStop: "Krabi", nights: 3)
            if let again = phone.legs.last {
                phone.renameLeg(again.id, country: "Thailand, again")
                check("renaming the second visit to a country leaves the first visit's lines",
                      phone.expenses.filter { $0.country == "Thailand" }.count == thaiLines)
            }

            let currencies = phone.expenses.map(\.currency)
            check("a country's money can change", phone.setCurrency(.usd, forLeg: thailand.id)
                  && phone.legs.first?.currency == .usd && phone.localCurrency == .usd)
            check("and every line already spent keeps its own", phone.expenses.map(\.currency) == currencies)

            let home = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-renames-home"))
            home.participant = .writer
            if let leg = home.legs.first, let stop = leg.segments.first {
                check("home renames nothing",
                      !home.renameSegment(stop.id, title: "Elsewhere") && !home.renameLeg(leg.id, country: "Elsewhere")
                      && !home.setCurrency(.usd, forLeg: leg.id))
            }
            Storage.forget("dithoi.library.checks-renames")
            Storage.forget("dithoi.library.checks-renames-home")
        }

        print("— a typed stop knows where it is —")
        section: do {
            // A slice of the bundled list's own format: countries, then cities
            // by country, largest first.
            let fixture = CityPositions(tsv: """
            #\tTH\tThailand
            #\tVN\tVietnam
            #\tUS\tUnited States
            TH\t13.754\t100.501\t5104476\tBangkok\tKrung Thep
            TH\t13.763\t100.478\t117793\tBangkok Noi
            TH\t18.790\t98.985\t127240\tChiang Mai\tChiangmai
            VN\t10.823\t106.630\t14002598\tHo Chi Minh City\tSaigon\tSài Gòn
            VN\t15.879\t108.335\t32757\tHoi An
            US\t39.802\t-89.644\t114394\tSpringfield
            """)
            check("a city is found inside its country",
                  fixture.position(of: "Chiang Mai", inCountry: "Thailand")?.latitude == 18.79)
            check("under another spelling, diacritics and all",
                  fixture.position(of: "Sài Gòn", inCountry: "Viet Nam")?.longitude == 106.63
                  && fixture.position(of: "Hội An", inCountry: "vietnam") != nil)
            check("the largest of two with the name", fixture.position(of: "bangkok", inCountry: "Thailand")?.latitude == 13.754)
            check("and never in another country",
                  fixture.position(of: "Springfield", inCountry: "Thailand") == nil
                  && fixture.position(of: "Chiang Mai", inCountry: "Atlantis") == nil)

            let typed = TripStore(storeKey: nil, ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-positions"))
            typed.cityList = { fixture }
            typed.setDayCount(20)
            guard let bangkok = typed.addLeg(country: "Thailand", currency: .thb, firstStop: "Bangkok", nights: 4),
                  let chiangMai = typed.addSegment(title: "Chiang Mai", nights: 5, toLeg: typed.legs[0].id),
                  let camp = typed.addSegment(title: "Doi Inthanon camp", nights: 2, toLeg: typed.legs[0].id) else {
                check("the stops were made", false)
                break section
            }
            let bkk = typed.addWaypoint(code: "BKK", city: "Bangkok", arrivalNote: "", toSegment: bangkok.id)
            let cnx = typed.addWaypoint(code: "CNX", city: "Chiang Mai", arrivalNote: "", toSegment: chiangMai.id)
            let doi = typed.addWaypoint(code: "DOI", city: "Doi Inthanon camp", arrivalNote: "", toSegment: camp.id)
            check("a typed waypoint gets its city's position", bkk?.hasLocation == true && cnx?.hasLocation == true)
            check("and one the list doesn't know still has none, rather than a guess",
                  doi?.hasLocation == false)
            check("so the distance to the next stop answers",
                  typed.kilometresToNextStop(fromLatitude: 13.75, longitude: 100.5) != nil)
            check("and standing in Bangkok is close to it",
                  typed.nearNextStop(latitude: 13.76, longitude: 100.5) != nil)

            // Renaming the stamp's city moves it; a city the list can't find
            // leaves no position behind rather than the old city's.
            if let cnx {
                typed.updateWaypoint(cnx.id, city: "Somewhere unlisted")
                check("a city changed to one the list can't find drops the old position",
                      typed.stamps.first { $0.id == cnx.id }?.hasLocation == false)
            }

            // The backfill fills blanks, and only blanks, without an edit.
            let quiet = TripStore(storeKey: nil, ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-positions-backfill"))
            quiet.cityList = { nil }
            quiet.addLeg(country: "Vietnam", currency: .vnd, firstStop: "Hoi An", nights: 3)
            if let stop = quiet.itinerary.allSegments.first,
               let hoi = quiet.addWaypoint(code: "HOI", city: "Hoi An", arrivalNote: "", toSegment: stop.id) {
                check("with no list, a typed waypoint has no position", !hoi.hasLocation)
                let stamped = quiet.stamps.map(\.updatedAt)
                quiet.cityList = { fixture }
                quiet.backfillWaypointPositions()
                check("the backfill finds it", quiet.stamps.first { $0.id == hoi.id }?.latitude == 15.879)
                check("and is not an edit anybody made", quiet.stamps.map(\.updatedAt) == stamped)
            }
            Storage.forget("dithoi.library.checks-positions")
            Storage.forget("dithoi.library.checks-positions-backfill")
        }

        print("— four holes the review found —")
        section: do {
            let phone = TripStore(storeKey: nil, snapshot: store.snapshot,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-holes"))

            // 1 · A waypoint with no position used to zero the legs on *both*
            // sides of it, because `kilometres(to:)` answers 0 when either end
            // is unlocated. A trip whose waypoints were typed has nothing but
            // those, so the headline stopped growing under "and counting".
            let before = phone.kilometresTravelled
            check("the trail has a distance to begin with", before > 0, "\(before) km")
            if let index = phone.stamps.firstIndex(where: { $0.earned && $0.code == "AYU" }) {
                phone.stamps[index].latitude = 0
                phone.stamps[index].longitude = 0
                let after = phone.kilometresTravelled
                check("a waypoint with no position is skipped, not counted as zero",
                      after > 0, "\(before) km -> \(after) km")
                check("and the trail still measures the places it does know",
                      after != before, "\(after) km")
            } else {
                check("there was an earned waypoint to strip", false)
            }

            // 2 · Appending was refused when it would take a `.finalStamp`
            // letter back. Removing the last unearned waypoint does the
            // opposite — it completes the trail and opens that letter on the
            // spot — and only one of the two guards existed.
            let solo = TripStore(storeKey: nil, snapshot: store.snapshot,
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-final"))
            for stamp in solo.stamps.live where !stamp.earned && stamp.code != "CJU" {
                solo.stamps[solo.stamps.firstIndex { $0.id == stamp.id }!].deletedAt = solo.now
            }
            guard let last = solo.stamps.live.first(where: { !$0.earned }) else {
                check("one waypoint was left unearned", false)
                break section
            }
            let openBefore = solo.letters.filter(\.isOpen).count
            check("removing the last unstood-in stop is refused",
                  solo.removalRefusal(ofWaypoint: last) != nil,
                  "\(solo.removalRefusal(ofWaypoint: last) ?? "allowed")")
            check("and the removal does not go through",
                  solo.removeWaypoint(last.id) == false)
            check("so no letter opens where nobody chose",
                  solo.letters.filter(\.isOpen).count == openBefore)

            // 3 · A removed code came free again, because `stamps.live` cannot
            // see a tombstone — so letter 06 could be handed to a stamp in
            // Busan that the writer never picked.
            let reuse = TripStore(storeKey: nil, snapshot: store.snapshot,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-reuse"))
            guard let hoi = reuse.stamps.live.first(where: { $0.code == "HOI" }),
                  let busan = reuse.itinerary.allSegments.first(where: { $0.title == "Busan" }) else {
                check("there was a Hội An waypoint and a Busan stop", false)
                break section
            }
            // Sealed to the *code*, which is the case the guard is about. The
            // packed trip's letter 06 depends on Hội An through the stamp's own
            // `unlocksLetter`, and that goes into the tombstone with it.
            reuse.letters.append(Letter(number: 99, title: "For the old town",
                                        writtenOn: reuse.now, condition: .stamp("HOI"),
                                        hint: "opens with the hoi stamp",
                                        paragraphs: ["Written before you left."],
                                        signature: "— me", sealedAt: reuse.now))
            check("the sealed letter's stamp can be removed", reuse.removeWaypoint(hoi.id))
            check("but its code cannot be given to another stop",
                  reuse.codeIsAvailable("HOI") == false)
            check("and adding one with it is refused",
                  reuse.addWaypoint(code: "HOI", city: "Busan", arrivalNote: "",
                                    toSegment: busan.id) == nil)
            // A place is the place, though — a new waypoint for the same city
            // firing the letter sealed to that city is right.
            check("while the city stays usable, because a place is the place",
                  reuse.addWaypoint(code: "HA", city: "Hội An", arrivalNote: "",
                                    toSegment: busan.id) != nil)

            // 4 · The print warning lists days, and a page and a moment on one
            // day are two soft photographs and one day to go and look at.
            let spec = BookSpec()
            let soft = PrintReadiness.measure(
                plan: phone.bookPlan,
                photos: [PhotoMeasurement(id: UUID(), dayNumber: 22, pixels: 800),
                         PhotoMeasurement(id: UUID(), dayNumber: 22, pixels: 900),
                         PhotoMeasurement(id: UUID(), dayNumber: 31, pixels: 700)],
                entriesWithoutPhoto: 0)
            check("a day with two soft photographs is named once",
                  soft.softSummary?.hasPrefix("Day 22 and day 31") == true,
                  "\(soft.softSummary ?? "nothing")")
            check("and both photographs are still counted",
                  soft.softPhotos.count == 3, "\(soft.softPhotos)")
            _ = spec
        }

        print("— moments print with their country —")
        do {
            // They used to be one section at the back, so a day-12 moment
            // printed a hundred pages after day 12. Built from the plan alone,
            // so every arrangement can be walked without a store.
            let legs = store.legs
            let entries = store.myEntries
            func moment(_ day: Int, photo: Bool = false, _ note: String = "A moment") -> Moment {
                Moment(capturedAt: store.start.addingTimeInterval(Double(day) * 86_400 + 3_600),
                       dayNumber: day, city: "", note: note, hasPhoto: photo,
                       photoID: photo ? "photo-\(day)-\(note)" : nil)
            }
            // Every moment a page draws: on a moments spread, or carried by its
            // country's opener.
            func drawn(_ spreads: [BookSpread]) -> [UUID] {
                spreads.flatMap { spread -> [UUID] in
                    switch spread {
                    case .moments(_, _, _, let left, let right): return left + right
                    case .countryOpener(_, _, _, _, _, _, _, _, let carried): return carried
                    default: return []
                    }
                }
            }
            func legIndex(forDay day: Int) -> Int? {
                legs.indices.first { day >= legs[$0].startDay && ($0 == legs.count - 1 || day < legs[$0].endDay) }
            }
            func lastContent(_ plan: BookPlan) -> Int {
                BookPlan.leftPage(ofSpreadAt: plan.spreads.count - 1 - plan.notesSpreadCount) - 1
            }

            let none = BookPlan.build(entries: entries, legs: legs, stamps: store.stamps)
            check("a book with no moments has no moments spreads",
                  none.momentSpreadCount == 0 && !none.sections.contains { $0.title.hasPrefix("Along the way") },
                  "\(none.sections.map(\.title))")

            // Six to a spread, so these are the boundaries: one, a full spread,
            // one past a full spread, and four spreads' worth — spread across
            // the whole trip, every third one a photograph.
            let span = max(store.dayCount, 1)
            for count in [1, 6, 7, 25] {
                let moments = (0..<count).map { moment(1 + $0 * span / count, photo: $0 % 3 == 0, "Moment \($0)") }
                let plan = BookPlan.build(entries: entries, legs: legs, stamps: store.stamps, moments: moments)

                // The reversal: walk the spreads back out and read what the
                // pages actually draw. A cap or an off-by-one loses records
                // silently, and this is what refuses to let it.
                check("every moment reaches exactly one page, in the order it happened",
                      drawn(plan.spreads) == moments.map(\.id),
                      "\(count) moments, drew \(drawn(plan.spreads).count)")
                let weights = Dictionary(uniqueKeysWithValues: moments.map {
                    ($0.id, BookPlan.momentWeight(hasPhoto: $0.photoID != nil))
                })
                check("and no page holds more than it can",
                      plan.spreads.allSatisfy { spread in
                          guard case .moments(_, _, _, let left, let right) = spread else { return true }
                          return [left, right].allSatisfy {
                              $0.reduce(0) { $0 + (weights[$1] ?? 0) } <= BookPlan.momentPageCapacity
                          } && !left.isEmpty
                      })
                check("and each one prints inside its own country's section",
                      moments.allSatisfy { moment in
                          guard let leg = legIndex(forDay: moment.dayNumber),
                                let index = plan.spreadIndex(containing: moment.id) else { return false }
                          let page = BookPlan.leftPage(ofSpreadAt: index)
                          let section = plan.sections.first { $0.firstPage <= page && page <= $0.lastPage }
                          return section?.title.hasPrefix(legs[leg].country) == true
                      })
                check("and after that country's last night, not at the back",
                      plan.spreads.enumerated().allSatisfy { index, spread in
                          guard case .moments(let group, _, _, _, _) = spread,
                                let leg = legs.first(where: { $0.id.uuidString == group }) else { return true }
                          let lastDay = plan.spreads.lastIndex { item in
                              guard case .day(let id) = item, let entry = entries.first(where: { $0.id == id }) else { return false }
                              return legIndex(forDay: entry.dayNumber).map { legs[$0].id } == leg.id
                          }
                          return lastDay.map { $0 < index } ?? true
                      } && plan.spreads.lastIndex { if case .moments = $0 { return true }; return false }
                          .map { $0 < (plan.spreads.firstIndex { if case .wholeTrip = $0 { return true }; return false } ?? .max) } ?? true)
                check("and there is no moments section of its own",
                      !plan.sections.contains { $0.title.hasPrefix("Along the way") },
                      "\(plan.sections.map(\.title))")
                check("the contents still cover every page up to the notes",
                      plan.sections.last?.lastPage == lastContent(plan),
                      "\(plan.sections.last?.lastPage ?? -1) of \(lastContent(plan))")
                check("and no section overlaps the one before it",
                      zip(plan.sections, plan.sections.dropFirst()).allSatisfy { $0.lastPage < $1.firstPage },
                      "\(plan.sections.map(\.pageRange))")
                check("and no spread is drawn twice",
                      Set(plan.spreads.map(\.id)).count == plan.spreads.count)
                check("and a moment is not counted as a day",
                      plan.dayCountInBook == entries.count)
                check("and every spread is one of the kinds the book counts",
                      3 + plan.contentsSpreadCount + plan.countryOpenerCount + plan.dayCountInBook
                          + plan.momentSpreadCount + plan.endmatterCount + plan.notesSpreadCount
                          == plan.spreads.count, "\(plan.spreads.count)")
            }

            // An odd page leaves the facing one for notes, rather than a
            // heading over nothing. Three in words is one page, and more than
            // an opener carries.
            let single = BookPlan.build(entries: entries, legs: legs, stamps: store.stamps,
                                        moments: [moment(3, "One"), moment(3, "Two"), moment(3, "Three")])
            check("a single page of moments faces a ruled page",
                  single.spreads.contains { if case .moments(_, _, _, let l, let r) = $0 { return l.count == 3 && r.isEmpty }; return false })

            // A short group rides on its country's opener instead.
            let carriedPlan = BookPlan.build(entries: entries, legs: legs, stamps: store.stamps,
                                             moments: [moment(3, "The noodle stall"), moment(4, "Rain")])
            check("two short moments print on the opener, not a spread of their own",
                  carriedPlan.momentSpreadCount == 0
                      && carriedPlan.spreads.contains {
                          if case .countryOpener(_, _, _, _, _, _, _, _, let carried) = $0 { return carried.count == 2 }
                          return false
                      })
            let long = String(repeating: "a", count: OpenerMoments.noteLimit + 1)
            let cases: [(String, [Moment], Bool)] = [
                ("nothing", [], false),
                ("one in words", [moment(3, "One")], true),
                ("two in words", [moment(3, "One"), moment(3, "Two")], true),
                ("three in words", [moment(3, "One"), moment(3, "Two"), moment(3, "Three")], false),
                ("one with a photo", [moment(3, photo: true, "One")], true),
                ("a photo and words", [moment(3, photo: true, "One"), moment(3, "Two")], false),
                ("two photos", [moment(3, photo: true, "One"), moment(3, photo: true, "Two")], false),
                ("a note past the limit", [moment(3, long)], false)
            ]
            for (name, group, expected) in cases {
                check("an opener carries \(name): \(expected)", BookPlan.openerCarries(group) == expected)
            }
            check("a country with one or two places lists its stops under the map, and three is a map",
                  BookPlan.openerListsStops(locatedPlaces: 1) && BookPlan.openerListsStops(locatedPlaces: 2)
                      && !BookPlan.openerListsStops(locatedPlaces: 3))
            check("and are found there",
                  carriedPlan.spreadIndex(containing: drawn(carriedPlan.spreads)[0])
                      .map { if case .countryOpener = carriedPlan.spreads[$0] { return true }; return false } ?? false)

            // At the airport, before day 1: they open the book, ahead of the
            // first country.
            let early = [moment(-2, "At Schiphol"), moment(0, "On the plane"), moment(3)]
            let withEarly = BookPlan.build(entries: entries, legs: legs, stamps: store.stamps, moments: early)
            let firstOpener = withEarly.spreads.firstIndex { if case .countryOpener = $0 { return true }; return false } ?? -1
            let beforeIndex = withEarly.spreads.firstIndex { if case .moments("before", _, _, _, _) = $0 { return true }; return false } ?? .max
            check("moments from before departure come before the first country",
                  beforeIndex < firstOpener && withEarly.sections.contains { $0.title == "Before we left" },
                  "\(beforeIndex) vs \(firstOpener)")
            check("and are not filed under it",
                  drawn(withEarly.spreads).prefix(2).elementsEqual(early.prefix(2).map(\.id)))

            // After the last day it is the last country's, the way a page is:
            // the last leg keeps every day from its start on.
            let late = moment(store.dayCount + 40, "After the flight")
            let withLate = BookPlan.build(entries: entries, legs: legs, stamps: store.stamps, moments: [late])
            check("a moment after the last day is the last country's",
                  withLate.spreadIndex(containing: late.id).map { index in
                      switch withLate.spreads[index] {
                      case .moments(let group, _, _, _, _): return group == legs.last?.id.uuidString
                      case .countryOpener(let id, _, _, _, _, _, _, _, _): return id == legs.last?.id
                      default: return false
                      }
                  } ?? false)
            // On no itinerary at all, like an orphaned page: kept, under Elsewhere.
            let stray = moment(5, "Off the map")
            let withStray = BookPlan.build(entries: [], legs: [], stamps: [], moments: [stray])
            check("a moment with no country to go in is still in the book, under Elsewhere",
                  drawn(withStray.spreads) == [stray.id] && withStray.sections.contains { $0.title == "Elsewhere" },
                  "\(withStray.sections.map(\.title))")

            // A country nobody wrote a night in, but somebody kept a moment.
            if legs.count >= 2 {
                let quiet = legs[1]
                let unwritten = entries.filter { legIndex(forDay: $0.dayNumber) != 1 }
                let plan = BookPlan.build(entries: unwritten, legs: legs, stamps: store.stamps,
                                          moments: [moment(quiet.startDay)])
                check("a country with a moment and no page still opens",
                      plan.spreads.contains { if case .countryOpener(let id, _, _, _, _, _, _, _, _) = $0 { return id == quiet.id }; return false })
            }

            // Cut into volumes: a country's moments stay with its days.
            let many = (0..<25).map { moment(1 + $0 * span / 25, "Moment \($0)") }
            for volumes in [2, 3] {
                let plan = BookPlan.build(entries: entries, legs: legs, stamps: store.stamps,
                                          moments: many, volumes: volumes)
                // Right after something of the same country in the same file:
                // its last night, its opener, or its previous moments page.
                func belongs(_ spread: BookSpread, to group: String) -> Bool {
                    switch spread {
                    case .day(let id):
                        guard let day = entries.first(where: { $0.id == id })?.dayNumber,
                              let leg = legIndex(forDay: day) else { return false }
                        return legs[leg].id.uuidString == group
                    case .countryOpener(let id, _, _, _, _, _, _, _, _): return id.uuidString == group
                    case .moments(let other, _, _, _, _): return other == group
                    default: return false
                    }
                }
                check("in \(volumes) volumes, a country's moments follow its last night in the same file",
                      plan.volumeSpreads.allSatisfy { volume in
                          volume.indices.allSatisfy { index in
                              guard case .moments(let group, _, _, _, _) = volume[index],
                                    UUID(uuidString: group) != nil else { return true }
                              return index > 0 && belongs(volume[index - 1], to: group)
                          }
                      })
                check("and every moment is in exactly one volume",
                      plan.volumeSpreads.flatMap(drawn) == many.map(\.id))
            }
        }

        print("— the book and the rest of the app —")
        do {
            // Emptied of the places `store` has met at by now, or there is no
            // "before" to look at.
            var unmet = store.snapshot
            unmet.meetingPlaces = []
            unmet.meetingPoint = StampedMeetingPoint(
                value: MeetingPoint(place: "", detail: "", localScript: "", setAt: .distantPast),
                updatedAt: .distantPast, setBy: .one)
            let phone = TripStore(storeKey: nil, snapshot: unmet,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-connect"))

            // Where we said we'd meet: the list the picker keeps, printed.
            let before = phone.bookPlan
            check("no meeting places, no spread and no contents row",
                  before.meetingSpreadCount == 0
                      && !before.sections.contains { $0.title == "Where we said we'd meet" },
                  "\(before.meetingSpreadCount) spreads")
            for (index, name) in ["The bridge", "Gate 3", "The blue door", "The pier", "Café Ba"].enumerated() {
                phone.setMeetingPoint(MeetingPoint(place: name, detail: "Detail \(index)",
                                                   localScript: "", setAt: phone.now))
            }
            let withPlaces = phone.bookPlan
            check("setting a meeting point rebuilds the book",
                  withPlaces == phone.freshBookPlan() && withPlaces.meetingSpreadCount > 0,
                  "\(withPlaces.meetingSpreadCount) spreads")
            check("and lists them under their own heading, before the whole trip",
                  BookPlan.contentsRows(withPlaces.sections).suffix(2).map(\.title)
                      == ["Where we said we'd meet", "The whole trip"],
                  "\(withPlaces.sections.map(\.title))")
            let places = phone.bookMeetingPlaces
            for count in [1, 4, 5, 12, 13] {
                let spreads = BookPlan.pagedSpreadCount(count: count, perPage: BookPlan.meetingPlacesPerPage)
                var drawn: [Int] = []
                for page in 0..<spreads {
                    for half in 0..<2 {
                        if let range = BookPlan.pagedRange(spread: page, half: half, count: count,
                                                           perPage: BookPlan.meetingPlacesPerPage) {
                            drawn += Array(range)
                        }
                    }
                }
                check("\(count) meeting places each print once", drawn == Array(0..<count), "\(drawn)")
            }
            check("a place nobody set never prints",
                  BookPlan.meetingPlacesInOrder([MeetingPoint(place: "  ", detail: "", localScript: "",
                                                              setAt: phone.now)]).isEmpty)
            let earlier = MeetingPoint(place: "Zebra crossing", detail: "", localScript: "",
                                       setAt: phone.now.addingTimeInterval(-86_400))
            check("and they print oldest first",
                  BookPlan.meetingPlacesInOrder(places + [earlier]).first?.place == "Zebra crossing")
            check("every spread is still one of the kinds the book counts",
                  3 + withPlaces.contentsSpreadCount + withPlaces.countryOpenerCount + withPlaces.dayCountInBook
                      + withPlaces.momentSpreadCount + withPlaces.endmatterCount + withPlaces.notesSpreadCount
                      == withPlaces.spreads.count)

            // A year ago today opens the book at the page it remembers.
            if let entry = phone.myEntries.first {
                let index = withPlaces.spreadIndex(containing: entry.id)
                check("a night's page is found in its book",
                      index.map { withPlaces.spreads[$0] == .day(entryID: entry.id) } ?? false)
            }
            let kept = phone.addMoment(note: "The one to remember")
            if let kept {
                let index = phone.bookPlan.spreadIndex(containing: kept.id)
                check("and so is a moment, on a moments page or carried by its opener",
                      index.map { spread in
                          switch phone.bookPlan.spreads[spread] {
                          case .moments(_, _, _, let l, let r): return (l + r).contains(kept.id)
                          case .countryOpener(_, _, _, _, _, _, _, _, let carried): return carried.contains(kept.id)
                          default: return false
                          }
                      } ?? false)
            }
            check("and something the book doesn't print is nowhere",
                  withPlaces.spreadIndex(containing: UUID()) == nil
                      && BookPlan.empty.spreadIndex(containing: phone.myEntries.first?.id ?? UUID()) == nil)

            // A missed night's composer offers that night's moments, finished
            // ones only.
            let unfinished = phone.addMoment(note: "")
            let onDay = phone.moments(onDay: phone.dayNumber)
            check("a night's strip holds that night's written-up moments",
                  onDay.contains { $0.id == kept?.id } && !onDay.contains { $0.id == unfinished?.id },
                  "\(onDay.map(\.note))")
            check("and nothing from another night",
                  phone.moments(onDay: phone.dayNumber + 1).allSatisfy { $0.dayNumber == phone.dayNumber + 1 })

            // The Book tab's early line.
            func readiness(_ soft: [Int], unfinished: Int) -> PrintReadiness {
                PrintReadiness(pageCount: 24, softPhotos: soft, missingPhotos: 0, estimatedMegabytes: 1,
                               unfinishedMoments: unfinished)
            }
            check("nothing to fix, no line", readiness([], unfinished: 0).earlyLine == nil)
            check("one soft photo names its day",
                  readiness([17], unfinished: 0).earlyLine == "Before it prints: a photo on day 17 is small for its page.",
                  readiness([17], unfinished: 0).earlyLine ?? "nil")
            check("two on one day are one day",
                  readiness([17, 17, 22], unfinished: 0).earlyLine
                      == "Before it prints: photos on day 17 and day 22 are small for their pages.",
                  readiness([17, 17, 22], unfinished: 0).earlyLine ?? "nil")
            check("an unfinished moment alone",
                  readiness([], unfinished: 1).earlyLine == "Before it prints: one moment has nothing in it yet.")
            check("and both, with the count spelled",
                  readiness([4], unfinished: 3).earlyLine
                      == "Before it prints: a photo on day 4 is small for its page, and three moments have nothing in them yet.",
                  readiness([4], unfinished: 3).earlyLine ?? "nil")
            check("and a moment from before they left is not 'day -2'",
                  readiness([-2], unfinished: 0).earlyLine?.contains("the days before you left") == true)
            let measured = PrintReadiness.measure(
                plan: withPlaces,
                photos: [PhotoMeasurement(id: UUID(), dayNumber: 22, pixels: 700),
                         PhotoMeasurement(id: UUID(), dayNumber: 9, pixels: 600),
                         PhotoMeasurement(id: UUID(), dayNumber: 30, pixels: 4_000)],
                entriesWithoutPhoto: 0)
            check("the soft records are named, earliest day first, and the sharp one isn't",
                  measured.softRecords.count == 2 && measured.softPhotos.sorted() == [9, 22])
        }

        print("— a moment is not a stamp —")
        do {
            // The whole argument for a second type. A moment records that
            // somebody stopped somewhere; it is not a waypoint with a place in
            // the order, and it is not a key a letter can be sealed to. If any
            // of these move, a noodle stall has become "Next stop" and a letter
            // has opened at one.
            let phone = TripStore(storeKey: nil, snapshot: store.snapshot,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-moments"))
            let earnedBefore = phone.earnedStamps.count
            let totalBefore = phone.orderedStamps.count
            let kmBefore = phone.kilometresTravelled
            let openBefore = phone.letters.filter(\.isOpen).count
            let nextBefore = phone.nextStamp?.code

            // Half a continent from the last stamp, which is what would show up
            // in the distance if a moment ever counted toward it.
            phone.addMoment(note: "The best coffee of the whole trip",
                            latitude: 35.6762, longitude: 139.6503)
            phone.addMoment(note: "Missed the last bus")

            check("a moment earns nothing", phone.earnedStamps.count == earnedBefore,
                  "\(earnedBefore) -> \(phone.earnedStamps.count)")
            check("and does not move the denominator",
                  phone.orderedStamps.count == totalBefore,
                  "\(totalBefore) -> \(phone.orderedStamps.count)")
            check("and walks nobody anywhere",
                  phone.kilometresTravelled == kmBefore,
                  "\(kmBefore) -> \(phone.kilometresTravelled) km")
            check("and opens no letter",
                  phone.letters.filter(\.isOpen).count == openBefore)
            check("and is never the next stop", phone.nextStamp?.code == nextBefore,
                  "\(nextBefore ?? "—") -> \(phone.nextStamp?.code ?? "—")")
            check("but it is kept", phone.moments.count == 2, "\(phone.moments.count)")

            // The type cannot be tombstoned into a syncable record: without
            // `updatedAt` it cannot conform to `SyncableRecord`, so it cannot
            // be `merged(with:)`, so it cannot be unioned into a payload by
            // somebody tidying. Same trick as the sealed letter's read receipt.
            let telltale = telltaleFields(of: Moment(capturedAt: phone.now, dayNumber: 1,
                                                     city: "Bangkok", note: ""))
            check("a moment has nothing to merge with, and no read receipt", telltale.isEmpty, "\(telltale)")

            // And the observer is standing in their own kitchen.
            let home = TripStore(storeKey: nil, snapshot: store.snapshot,
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-moments-home"))
            home.participant = .writer
            home.writeTo(.one)
            check("home cannot keep one",
                  home.addMoment(note: "Thinking about you") == nil && home.moments.isEmpty,
                  "\(home.moments.count)")

            // At the airport, five days early. `dayNumber` clamps to 1, so the
            // moment used to be filed as day 1 in the first stop's city — a
            // place they had not reached, printed in the book as if they had.
            let early = TripStore(storeKey: nil, snapshot: store.snapshot,
                                  clock: { Calendar.trip.date(byAdding: .day, value: -5,
                                                              to: store.snapshot.start)! },
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-moments-early"))
            let schiphol = early.addMoment(note: "Gate D7, far too early")
            check("a moment before departure is kept", schiphol != nil)
            check("on its true day, not day 1",
                  schiphol?.dayNumber == -4 && schiphol?.isBeforeDeparture == true,
                  "\(schiphol?.dayNumber ?? 99)")
            check("and in no city it hadn't reached",
                  schiphol?.city == "" && schiphol?.place == nil, schiphol?.city ?? "nil")
            check("and says so rather than printing a separator",
                  schiphol?.caption == "before we left", schiphol?.caption ?? "nil")
            if let schiphol {
                early.setStart(Calendar.trip.date(byAdding: .day, value: 3, to: early.start)!)
                let moved = early.moments.first { $0.id == schiphol.id }
                check("a later departure keeps it before departure",
                      moved?.isBeforeDeparture == true && moved?.dayNumber == -4)
            }

            // A trip with nowhere in it — which every first launch is. The
            // em-dash is what a label says; `countryNow` already learned not
            // to write it into a record.
            let blank = TripStore(storeKey: nil, snapshot: store.snapshot,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-moments-blank"))
            // Emptied by hand rather than through `removeLeg`, which refuses
            // the last country here: it holds the last stamps nobody has stood
            // in, and a letter is sealed to the last stamp.
            blank.itinerary = ItineraryDocument(legs: [])
            let nowhere = blank.addMoment(note: "Somewhere")
            check("a moment on a blank trip stores no em-dash",
                  nowhere?.city == "" && nowhere?.caption == "day \(blank.dayNumber)",
                  "\(nowhere?.city ?? "nil") / \(nowhere?.caption ?? "nil")")
            check("and one on a planned trip names the stop",
                  phone.moments.last?.caption == "day \(phone.dayNumber) · \(phone.currentCity)",
                  phone.moments.last?.caption ?? "nil")
            check("a legacy em-dash reads as no place",
                  Moment(capturedAt: phone.now, dayNumber: 2, city: "—", note: "").caption == "day 2")

            // The full list, grouped by where each run of moments was kept.
            func kept(_ day: Int, _ city: String, _ hour: Int) -> Moment {
                Moment(capturedAt: Calendar.trip.date(byAdding: .hour, value: day * 24 + hour,
                                                      to: store.snapshot.start)!,
                       dayNumber: day, city: city, note: "\(city) \(day)")
            }
            let run = [kept(-2, "", 9), kept(3, "Bangkok", 10), kept(4, "Bangkok", 9),
                       kept(9, "Chiang Mai", 12), kept(9, "", 18), kept(40, "Bangkok", 8)]
            let groups = Moment.groupedByStop(run.shuffled())
            check("moments group by consecutive place, newest first",
                  groups.map(\.heading) == ["Bangkok · day 40", "Day 9", "Chiang Mai · day 9",
                                            "Bangkok · days 3–4", "Before we left"],
                  "\(groups.map(\.heading))")
            check("and newest first inside a group",
                  groups.first { $0.heading == "Bangkok · days 3–4" }?.moments.map(\.dayNumber) == [4, 3])
            check("a group's id is borrowed, not minted",
                  Moment.groupedByStop(run).map(\.id) == Moment.groupedByStop(run.reversed()).map(\.id)
                      && Set(groups.map(\.id)).isSubset(of: Set(run.map(\.id))))

            // One formula for distance, used by the headline and by Next stop.
            let bkk = (13.7563, 100.5018), cnx = (18.7883, 98.9853)
            let km = Geo.kilometres(bkk.0, bkk.1, cnx.0, cnx.1)
            check("Bangkok to Chiang Mai is about 580 km", (560...600).contains(Int(km)), "\(Int(km))")
            let a = Stamp(code: "BKK", city: "Bangkok", index: 0, arrivalNote: "",
                          latitude: bkk.0, longitude: bkk.1)
            let b = Stamp(code: "CNX", city: "Chiang Mai", index: 1, arrivalNote: "",
                          latitude: cnx.0, longitude: cnx.1)
            check("and a stamp measures with the same one", a.kilometres(to: b) == km)

            // "You look close" — a suggestion the dialog still has to confirm.
            let near = TripStore(storeKey: nil, snapshot: store.snapshot,
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-moments-near"))
            if let next = near.nextStamp {
                func place(_ latitude: Double, _ longitude: Double) {
                    near.stamps = near.stamps.map { stamp in
                        guard stamp.id == next.id else { return stamp }
                        var placed = stamp
                        placed.latitude = latitude
                        placed.longitude = longitude
                        return placed
                    }
                }
                // Asked from nought-nought, which is where a stop nobody placed
                // would seem to be.
                place(0, 0)
                check("no nudge toward a stop nobody placed",
                      near.nearNextStop(latitude: 0, longitude: 0) == nil)
                check("and no distance to one",
                      near.kilometresToNextStop(fromLatitude: 0, longitude: 0) == nil)
                place(cnx.0, cnx.1)
                check("the distance to the next stop is measured from here",
                      near.kilometresToNextStop(fromLatitude: cnx.0, longitude: cnx.1) == 0
                          && near.kilometresToNextStop(fromLatitude: bkk.0, longitude: bkk.1) == Int(km.rounded()))
                check("a fix inside the radius suggests the next stop",
                      near.nearNextStop(latitude: 18.80, longitude: 99.02)?.id == next.id)
                check("one outside it suggests nothing",
                      near.nearNextStop(latitude: 18.95, longitude: 99.20) == nil)
                _ = near.arrive(at: near.stamps.first { $0.id == next.id }!)
                check("an earned stop is never suggested again",
                      near.nearNextStop(latitude: 18.7883, longitude: 98.9853)?.id != next.id)
            }
            let nearHome = TripStore(storeKey: nil, snapshot: store.snapshot,
                                     ritual: SilentRitualScheduler(),
                                     library: TripLibrary(key: "dithoi.library.checks-moments-nearhome"))
            nearHome.participant = .writer
            nearHome.writeTo(.one)
            nearHome.stamps = nearHome.stamps.map { var s = $0; s.latitude = 18.7883; s.longitude = 98.9853; return s }
            check("the observer is never nudged",
                  nearHome.nearNextStop(latitude: 18.7883, longitude: 98.9853) == nil)
            early.stamps = early.stamps.map { var s = $0; s.latitude = 18.7883; s.longitude = 98.9853; return s }
            check("nor anybody before departure",
                  early.nearNextStop(latitude: 18.7883, longitude: 98.9853) == nil)

            // A moment kept on the stamp screen is filed under the stamp.
            let atStamp = phone.addMoment(note: "Here at last", city: "  Huế ")
            check("a moment can be filed under a stamp's city",
                  atStamp?.city == "Huế", atStamp?.city ?? "nil")
            check("but not before departure",
                  early.addMoment(note: "", city: "Huế")?.city == "")

            // "Just keep the spot": nothing written, no photograph — kept, and
            // left out of the book until it is finished.
            let book = TripStore(storeKey: nil, snapshot: store.snapshot,
                                 ritual: SilentRitualScheduler(),
                                 library: TripLibrary(key: "dithoi.library.checks-moments-book"))
            book.addMoment(note: "Written")
            let spot = book.addMoment(note: "   ")
            check("a spot with nothing in it is unfinished",
                  spot?.isUnfinished == true && book.moments.count == 2)
            check("and doesn't print",
                  book.printedMoments.map(\.id) == book.moments.filter { !$0.isUnfinished }.map(\.id)
                      && book.printedMoments.count == 1)
            check("and the print screen says so",
                  book.printReadiness(photoPixels: { _ in nil }).unfinishedMoments
                      == (book.features.printedBooks ? 1 : 0))
            check("tonight's page is offered today's",
                  book.unfinishedToday.map(\.id) == [spot?.id].compactMap { $0 })
            if var finished = spot {
                finished.note = "The bus with the goat"
                book.updateMoment(finished)
                check("finishing it puts it in the book",
                      book.printedMoments.count == 2 && book.unfinishedMoments.isEmpty)
            }
            check("the line names one, or spells the count",
                  PrintReadiness(pageCount: 1, softPhotos: [], missingPhotos: 0, estimatedMegabytes: 1,
                                 unfinishedMoments: 1).unfinishedLine?.hasPrefix("One moment with nothing in it") == true
                      && PrintReadiness(pageCount: 1, softPhotos: [], missingPhotos: 0, estimatedMegabytes: 1,
                                        unfinishedMoments: 3).unfinishedLine?.hasPrefix("Three moments with nothing in them") == true
                      && PrintReadiness(pageCount: 1, softPhotos: [], missingPhotos: 0,
                                        estimatedMegabytes: 1).unfinishedLine == nil)

            // The replay: the trail, day by day, ending on the trail's own number.
            let played = TripStore(storeKey: nil, snapshot: store.snapshot,
                                   ritual: SilentRitualScheduler(),
                                   library: TripLibrary(key: "dithoi.library.checks-replay"))
            let replay = played.trailReplay
            let frames = replay.days.map { replay.frame(atDay: $0) }
            // Only what was earned by its first day. This used to be "nothing
            // earned, unless some stamp sits before day 1", and it passed on
            // the start-date bug: this store had taken the other phone's +3
            // start without its own stamps moving, which put Bangkok on day -2.
            // With the dates converged, Bangkok is honestly earned on day 1.
            let opening = replay.frame(atDay: replay.days.lowerBound)
            check("the replay starts with only what was earned by then",
                  opening.stamps.allSatisfy {
                      played.dayNumber(for: $0.earnedOn ?? .distantPast) <= replay.days.lowerBound
                  } && opening.stamps.count < replay.last.stamps.count,
                  "\(opening.stamps.map(\.code)) on day \(replay.days.lowerBound)")
            check("and ends on the trail's own headline",
                  replay.last.kilometres == played.kilometresTravelled
                      && Set(replay.last.stamps.map(\.id)) == Set(played.earnedStamps.map(\.id)),
                  "\(replay.last.kilometres) vs \(played.kilometresTravelled)")
            check("and never goes backwards",
                  zip(frames, frames.dropFirst()).allSatisfy {
                      $0.stamps.count <= $1.stamps.count && $0.kilometres <= $1.kilometres
                          && $0.moments.count <= $1.moments.count
                  })
            let gate = Moment(capturedAt: Calendar.trip.date(byAdding: .day, value: -2, to: played.start)!,
                              dayNumber: -1, city: "", note: "Gate D7", latitude: 52.31, longitude: 4.77)
            let withGate = TrailReplay(stamps: [], moments: [gate], start: played.start, dayCount: 10)
            check("a moment before departure is day 0 of the replay",
                  withGate.days.lowerBound == 0 && withGate.frame(atDay: 0).moments.map(\.id) == [gate.id])
            check("a trail with no positions has nothing to replay",
                  TrailReplay(stamps: played.stamps.map { var s = $0; s.latitude = 0; s.longitude = 0; return s },
                              moments: [], start: played.start, dayCount: 10).isEmpty)

            // Tonight's page borrows a moment's photograph as a copy, never the file.
            let copies = PhotoStore(directoryName: "DuplicateCheck")
            copies.eraseAll()
            let copyBase = Storage.directory("DuplicateCheck")
            try? Data("jpeg".utf8).write(to: copyBase.appendingPathComponent("original.jpg"))
            try? Data("jpeg".utf8).write(to: copyBase.appendingPathComponent("original-thumb.jpg"))
            let copied = copies.duplicate("original")
            check("a borrowed photograph is a new file",
                  copied != nil && copied != "original" && copies.exists(copied ?? ""))
            copies.delete("original")
            check("and survives the original being deleted",
                  copies.exists(copied ?? "") && !copies.exists("original"))
            copies.eraseAll()

            let tonight = TripStore(storeKey: nil, snapshot: store.snapshot,
                                    ritual: SilentRitualScheduler(),
                                    library: TripLibrary(key: "dithoi.library.checks-tonight"))
            tonight.addMoment(note: "Written up")
            tonight.addMoment(note: "")
            tonight.restoreMoment(Moment(capturedAt: Calendar.trip.date(byAdding: .day, value: -1, to: tonight.now)!,
                                         dayNumber: 2, city: "Bangkok", note: "Yesterday"))
            check("tonight's page offers today's written-up moments only",
                  tonight.momentsToday.map(\.note) == ["Written up"])

            // A year ago today, from the shelf.
            let memoryDay = Calendar.trip.date(from: DateComponents(year: 2027, month: 3, day: 14, hour: 20))!
            func shelved(_ moments: [Moment], _ pages: [JournalEntry], role: Traveller = .one,
                         observer: Bool = false) -> ShelvedTrip {
                var snap = store.snapshot
                snap.tripID = UUID()
                // Day 5 is the fourteenth, which is what the pages say.
                snap.start = Calendar.trip.date(from: DateComponents(year: 2025, month: 3, day: 10))!
                snap.moments = moments
                snap.journal = pages
                snap.role = role
                snap.participant = observer ? .writer : .one
                return ShelvedTrip(summary: TripSummary(id: snap.tripID, name: "Last spring", start: snap.start,
                                                        dayCount: 14, countries: [], pageCount: 0,
                                                        nightsAway: 13, stampsEarned: 0, stampsTotal: 0,
                                                        spentHome: 0, homeCurrency: .eur, lettersDelivered: 0,
                                                        lettersSealed: 0, status: .archived, closedOn: nil,
                                                        printedOn: nil, lastSyncedAt: nil),
                                   snapshot: (try? JSONEncoder().encode(snap)) ?? Data())
            }
            func on(_ y: Int, _ m: Int, _ d: Int) -> Date {
                Calendar.trip.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
            }
            let lastYear = Moment(capturedAt: on(2026, 3, 14), dayNumber: 5, city: "Hội An", note: "Lanterns")
            let thisYear = Moment(capturedAt: on(2027, 3, 14), dayNumber: 5, city: "Hội An", note: "Too new")
            let blankSpot = Moment(capturedAt: on(2025, 3, 14), dayNumber: 5, city: "Huế", note: "")
            let mine = JournalEntry(dayNumber: 5, date: on(2025, 3, 14), city: "Huế", line: "Rain all day",
                                    tags: [], hasPhoto: false, photoID: nil, author: .one)
            let theirs = JournalEntry(dayNumber: 5, date: on(2025, 3, 14), city: "Huế", line: "Not mine",
                                      tags: [], hasPhoto: false, photoID: nil, author: .two)
            let shelf = [shelved([lastYear, thisYear, blankSpot], [mine, theirs])]
            let found = TripLibrary.memories(in: shelf, on: memoryDay)
            check("a year ago today finds last year's moment and my page",
                  found.map(\.words) == ["Lanterns", "Rain all day"], "\(found.map(\.words))")
            check("and says how long ago",
                  found.map(\.heading) == ["A year ago today", "Two years ago today"])
            check("never this year's, an empty spot, or the other traveller's page",
                  !found.contains { ["Too new", "", "Not mine"].contains($0.words) })
            check("a memory's id is the record's",
                  found.map(\.id) == [lastYear.id, mine.id]
                      && TripLibrary.memories(in: shelf, on: memoryDay).map(\.id) == found.map(\.id))
            check("an observer's shelf remembers nothing",
                  TripLibrary.memories(in: [shelved([lastYear], [], observer: true)], on: memoryDay).isEmpty)
            let leap = Moment(capturedAt: on(2024, 2, 29), dayNumber: 3, city: "Seoul", note: "Leap day")
            check("29 February is quiet on the 28th and the 1st",
                  TripLibrary.memories(in: [shelved([leap], [])], on: on(2025, 2, 28)).isEmpty
                      && TripLibrary.memories(in: [shelved([leap], [])], on: on(2025, 3, 1)).isEmpty
                      && TripLibrary.memories(in: [shelved([leap], [])], on: on(2028, 2, 29)).count == 1)
            check("an empty shelf has no memories", TripLibrary.memories(in: [], on: memoryDay).isEmpty)

            // Closed: the snapshot is frozen and names these photographs.
            blank.closeTrip()
            let countBefore = blank.moments.count
            check("a closed trip keeps no new moment",
                  blank.addMoment(note: "After the end") == nil && blank.moments.count == countBefore)
            if let first = blank.moments.first {
                blank.deleteMoment(first.id)
                check("and deletes none it already had", blank.moments.count == countBefore)
            }
            check("and restores none", !blank.restoreMoment(kept(2, "Lisbon", 0)))
            check("the observer restores none", !home.restoreMoment(kept(2, "Lisbon", 0)))
        }

        print("— the payload carries exactly what it is allowed to —")
        do {
            // The third structural promise, after the sealed letter's missing
            // read receipt and the widget's scalars-only snapshot. Until now
            // the journal's absence was asserted only behaviourally — one store
            // writes a page, the other syncs, the page isn't there. That check
            // is real, but it only fails once somebody has already shipped the
            // field and written a test that exercises it.
            //
            // This is the list, written down. Adding to the payload now means
            // editing this array, in the open, on purpose.
            // `letterKeys` was added deliberately, which is what this array is
            // for: it holds the travellers' **public** keys so the observer can
            // seal a drop to the phone it is addressed to. A public key is
            // public by construction, the private half never leaves the
            // Keychain, and without it the letters in a shared CloudKit zone are
            // readable by the other traveller and unconditionally by the zone's
            // owner. Nothing about any letter is here.
            let allowed = ["tripID", "settings", "names", "itinerary", "expenses", "stamps",
                           "meetingPoint", "meetingPlaces", "forgottenMeetingPlaces", "settlements",
                           "dayPlans", "showCards", "letterKeys"]
            let labels = Mirror(reflecting: SyncPayload.empty()).children.compactMap(\.label)
            check("the payload carries exactly what it is allowed to",
                  labels == allowed, "\(labels)")

            // And the screen that tells somebody what travels has to agree with
            // it. The old list was written down by hand in `SampleTrip` — six
            // sentences somebody typed, stored per trip, and *empty on every
            // trip made through onboarding*, so the screen promising the
            // journal stays private listed nothing at all. Derived now, and
            // pinned to the payload rather than to a copywriter.
            let travels = store.whatTravels
            check("the sharing screen has something to say on a real trip",
                  !travels.isEmpty)
            check("nothing claims to be shared that the payload doesn't carry",
                  travels.filter(\.isShared).allSatisfy { line in
                      !line.fields.isEmpty && line.fields.allSatisfy(labels.contains)
                  },
                  "\(travels.filter(\.isShared).flatMap(\.fields).filter { !labels.contains($0) })")
            check("and nothing kept private is on the payload after all",
                  travels.filter { !$0.isShared }.allSatisfy(\.fields.isEmpty),
                  "a private line naming a payload field is a promise the merge breaks")
            // The four that must never travel, held against the list above
            // rather than the payload: that one already fails on a stray field,
            // and the way past it is to add the name to the list.
            check("and nobody has let a private one onto that list",
                  Set(allowed).isDisjoint(with: ["journal", "pageDrafts", "letters", "moments", "documents"]))
            // Moments, pins and the trail read a position too, so a line that
            // says only Separated does is a promise the code already broke.
            check("the location line doesn't claim only Separated reads it",
                  !travels.contains { $0.detail.contains("Separated is on") })
            check("and it admits a pin's spot leaves the phone",
                  travels.contains { $0.title == "Where you are" && $0.detail.contains("pin") })
            // A pinned meeting point is a position on the payload: the
            // `MeetingPoint` carries it, and the point is shared.
            check("and that a pinned meeting point does too",
                  travels.contains { $0.title == "Where you are" && $0.detail.contains("pinned meeting point") })
        }

        print("— the book's map and its moments —")
        do {
            // The map is arithmetic so it can be swept. A point off the page is
            // invisible in a screenshot of one trip and certain in some other.
            func stamp(_ code: String, _ lat: Double, _ lon: Double, _ index: Int) -> Stamp {
                Stamp(code: code, city: code, index: index, earnedOn: Date(), arrivalNote: "",
                      latitude: lat, longitude: lon)
            }
            let shapes: [(String, [Stamp])] = [
                ("Thailand to Korea", [stamp("BKK", 13.75, 100.50, 1), stamp("CNX", 18.79, 98.98, 2),
                                       stamp("HUE", 16.46, 107.59, 3), stamp("SEL", 37.57, 126.98, 4)]),
                ("north to south", [stamp("OSL", 59.91, 10.75, 1), stamp("ROM", 41.90, 12.50, 2)]),
                ("across the antimeridian", [stamp("SUV", -18.14, 178.44, 1), stamp("APW", -13.83, -171.76, 2)]),
                ("two stamps in one spot and one elsewhere", [stamp("A", 10, 10, 1), stamp("B", 10, 10, 2),
                                                             stamp("C", 11, 12, 3)]),
                ("near the pole", [stamp("LYR", 78.22, 15.65, 1), stamp("NAL", 78.92, 11.93, 2)])
            ]
            for (name, stamps) in shapes {
                let map = BookMap.fit(stamps, padding: 0.1)
                let inside = map?.marks.allSatisfy {
                    (0.1 - 1e-9...0.9 + 1e-9).contains($0.point.x) && (0.1 - 1e-9...0.9 + 1e-9).contains($0.point.y)
                } ?? false
                check("the map keeps every place on the page: \(name)", inside,
                      "\(map?.marks.map { ($0.code, $0.point.x, $0.point.y) } ?? [])")
            }
            // Two points always fill the square, so the short way round needs a
            // third to show: drawn the long way, Tonga lands west of Fiji.
            if let pacific = BookMap.fit([stamp("SUV", -18.14, 178.44, 1), stamp("TBU", -21.14, -175.20, 2),
                                          stamp("APW", -13.83, -171.76, 3)]) {
                let x = pacific.marks.map(\.point.x)
                check("and Fiji, Tonga, Samoa run west to east, the short way", x[0] < x[1] && x[1] < x[2], "\(x)")
            }
            if let tall = BookMap.fit(shapes[1].1) {
                let dx = abs(tall.marks[0].point.x - tall.marks[1].point.x)
                let dy = abs(tall.marks[0].point.y - tall.marks[1].point.y)
                check("and keeps its shape: Oslo to Rome stays tall", dy > dx * 3 && tall.marks[0].point.y < tall.marks[1].point.y,
                      "dx \(dx) dy \(dy)")
            }
            // Names never print through each other, and a place visited twice
            // is named once.
            if let route = BookMap.fit(shapes[0].1 + [stamp("AYU", 14.35, 100.57, 5), stamp("BK2", 13.75, 100.50, 6)]) {
                let labels = route.labels(all: true)
                let boxes = labels.map { label -> (ClosedRange<Double>, ClosedRange<Double>) in
                    let x = label.onLeft ? (label.point.x - 0.32)...(label.point.x - 0.02)
                                         : (label.point.x + 0.02)...(label.point.x + 0.32)
                    return (x, (label.point.y - 0.025)...(label.point.y + 0.025))
                }
                let clear = zip(boxes.indices, boxes).allSatisfy { i, a in
                    boxes[(i + 1)...].allSatisfy { b in !(a.0.overlaps(b.0) && a.1.overlaps(b.1)) }
                }
                check("no two names on the map print over each other", clear, "\(labels.map(\.text))")
                check("and every name stays on the page",
                      boxes.allSatisfy { $0.0.lowerBound >= 0 && $0.0.upperBound <= 1 })
                check("and Bangkok out and home is one name",
                      labels.filter { $0.text == "BKK" || $0.text == "BK2" }.count == 1, "\(labels.map(\.text))")
            }
            // A gap wide enough to clear a moment's diamond still keeps every
            // name clear of every other and on the page.
            if let route = BookMap.fit(shapes[0].1 + [stamp("AYU", 14.35, 100.57, 5)]) {
                let gap = 0.06
                let labels = route.labels(all: true, gap: gap)
                let boxes = labels.map { label -> (ClosedRange<Double>, ClosedRange<Double>) in
                    let x = label.onLeft ? (label.point.x - gap - 0.3)...(label.point.x - gap)
                                         : (label.point.x + gap)...(label.point.x + gap + 0.3)
                    return (x, (label.point.y - 0.025)...(label.point.y + 0.025))
                }
                check("with a wider gap, names still never print over each other",
                      zip(boxes.indices, boxes).allSatisfy { i, a in
                          boxes[(i + 1)...].allSatisfy { b in !(a.0.overlaps(b.0) && a.1.overlaps(b.1)) }
                      } && boxes.allSatisfy { $0.0.lowerBound >= 0 && $0.0.upperBound <= 1 },
                      "\(labels.map(\.text))")
            }
            check("one place is a dot, not a trail",
                  BookMap.fit([stamp("A", 10, 10, 1), stamp("B", 10, 10, 2)]) == nil
                      && BookMap.fit([stamp("A", 10, 10, 1)]) == nil)
            check("an unearned or unplaced stamp is not drawn",
                  BookMap.fit([stamp("A", 10, 10, 1),
                               Stamp(code: "B", city: "B", index: 2, arrivalNote: "", latitude: 20, longitude: 20),
                               stamp("C", 0, 0, 3)]) == nil)

            // An opener frames its own country. Fitted to the whole trip,
            // Vietnam's opener was one green dot beside the jump to Seoul.
            let trip = [stamp("BKK", 13.75, 100.50, 1), stamp("CNX", 18.79, 98.98, 2),
                        stamp("HAN", 21.03, 105.85, 3), stamp("HUE", 16.46, 107.59, 4),
                        stamp("HOI", 15.88, 108.33, 5), stamp("SEL", 37.57, 126.98, 6)]
            let vietnam = Set(trip[2...4].map(\.id))
            if let opener = BookMap.fit(trip, highlighting: vietnam, framing: vietnam),
               let whole = BookMap.fit(trip, highlighting: vietnam) {
                let own = opener.marks.filter { vietnam.contains($0.id) }
                func extent(_ marks: [BookMap.Mark]) -> Double {
                    let xs = marks.map(\.point.x), ys = marks.map(\.point.y)
                    return max((xs.max() ?? 0) - (xs.min() ?? 0), (ys.max() ?? 0) - (ys.min() ?? 0))
                }
                check("an opener's own stops stay inside the margins",
                      own.allSatisfy { (0.1 - 1e-9...0.9 + 1e-9).contains($0.point.x) && (0.1 - 1e-9...0.9 + 1e-9).contains($0.point.y) },
                      "\(own.map { ($0.code, $0.point.x, $0.point.y) })")
                check("and fill the map rather than sitting in a corner of it",
                      extent(own) >= 0.6,
                      "\(extent(own)) framed, \(extent(whole.marks.filter { vietnam.contains($0.id) })) unframed")
                check("while the rest of the route runs off the edge",
                      opener.marks.contains { $0.code == "SEL" && ($0.point.y < 0 || $0.point.x > 1) })
                check("and no name is printed for a place past the edge",
                      opener.labels(all: false).allSatisfy { label in vietnam.contains(label.id) }
                          && opener.labels(all: true).allSatisfy { (0...1).contains($0.point.x) && (0...1).contains($0.point.y) })
                check("the whole-trip map is unchanged by any of it",
                      BookMap.fit(trip) == BookMap.fit(trip, framing: []))
            }
            // A country with one stop is a dot in a city-sized frame, not an
            // infinite zoom: centred, with its neighbours off the page.
            let hue = Set([trip[3].id])
            if let one = BookMap.fit(trip, highlighting: hue, framing: hue),
               let dot = one.marks.first(where: { $0.code == "HUE" }) {
                check("a one-stop country is centred on its map",
                      near(dot.point.x, 0.5, 1e-9) && near(dot.point.y, 0.5, 1e-9), "\(dot.point)")
            } else {
                check("a one-stop country still has a map", false)
            }
            check("a frame naming nowhere drawn is no map",
                  BookMap.fit(trip, framing: [UUID()]) == nil)
            // Moments ride on the same projection, and move nothing.
            let onBangkok = Moment(capturedAt: Date(), dayNumber: 2, city: "Bangkok", note: "x",
                                   latitude: 13.75, longitude: 100.50)
            let farAway = Moment(capturedAt: Date(), dayNumber: 3, city: "Doha", note: "layover",
                                 latitude: 25.27, longitude: 51.52)
            if let plain = BookMap.fit(trip), let withMoments = BookMap.fit(trip, moments: [onBangkok, farAway]) {
                let bkk = withMoments.marks.first { $0.code == "BKK" }?.point
                let diamond = withMoments.moments.first { $0.id == onBangkok.id }?.point
                check("a moment where a stamp is lands on the stamp's point",
                      bkk.map { b in diamond.map { near(b.x, $0.x, 1e-9) && near(b.y, $0.y, 1e-9) } ?? false } ?? false)
                check("and a layover half a world away doesn't move the frame",
                      plain.marks == withMoments.marks)
                check("and no moment is ever named",
                      withMoments.labels(all: true).allSatisfy { label in withMoments.marks.contains { $0.id == label.id } })
            }
            check("a moment with no position isn't drawn",
                  BookMap.fit(trip, moments: [Moment(capturedAt: Date(), dayNumber: 1, city: "", note: "x")])?.moments.isEmpty == true)
            // The replay's first frame may be the only place yet.
            if let lone = BookMap.fit([trip[0]], allowsSinglePlace: true) {
                check("a replay of one place is a centred dot",
                      near(lone.marks[0].point.x, 0.5, 1e-9) && near(lone.marks[0].point.y, 0.5, 1e-9))
            } else {
                check("a replay of one place still draws", false)
            }
            check("while the book still refuses one place",
                  BookMap.fit([trip[0]]) == nil)

            // Framing across the antimeridian: Tonga and Samoa, with Fiji the
            // context to the west.
            let pacificTrip = [stamp("SUV", -18.14, 178.44, 1), stamp("TBU", -21.14, -175.20, 2),
                               stamp("APW", -13.83, -171.76, 3)]
            let polynesia = Set(pacificTrip[1...2].map(\.id))
            if let framed = BookMap.fit(pacificTrip, highlighting: polynesia, framing: polynesia) {
                let x = framed.marks.map(\.point.x)
                check("framing across the antimeridian keeps the short way round",
                      x[0] < x[1] && x[1] < x[2] && x[0] < 0.1, "\(x)")
            }

            // Moments are packed by what they hold. Walk every arrangement of
            // up to eight and make sure each lands once, in order, and that no
            // page holds more than it can.
            for count in 0...8 {
                for mask in 0..<(1 << count) {
                    let flags = (0..<count).map { mask & (1 << $0) != 0 }
                    let pages = BookPlan.momentPages(photoFlags: flags)
                    let flat = pages.flatMap { Array($0) }
                    guard flat == Array(0..<count),
                          pages.allSatisfy({ page in
                              page.reduce(0) { $0 + BookPlan.momentWeight(hasPhoto: flags[$1]) }
                                  <= BookPlan.momentPageCapacity && !page.isEmpty
                          })
                    else {
                        check("every moment lands on one page, in order, within the page", false, "\(flags)")
                        continue
                    }
                }
            }
            check("every moment lands on one page, in order, within the page", true)
            check("three in words to a page, two photographs, or one of each",
                  BookPlan.momentPages(photoFlags: [false, false, false]).count == 1
                      && BookPlan.momentPages(photoFlags: [true, true]).count == 1
                      && BookPlan.momentPages(photoFlags: [true, false]).count == 1
                      && BookPlan.momentPages(photoFlags: [true, true, true]).count == 2)
        }

        print("— a page with more on it —")
        do {
            let library = TripLibrary(key: "dithoi.library.checks-page-extras")
            library.erase()
            // Day 40, so the pages for days 30 and 31 are nights that have
            // happened: the store refuses a page for a night still to come.
            let extrasTrip = store.snapshot
            let phone = TripStore(storeKey: nil, snapshot: extrasTrip,
                                  clock: { Calendar.trip.date(byAdding: .day, value: 39,
                                                              to: extrasTrip.start)! },
                                  ritual: SilentRitualScheduler(), library: library)
            // Old pages carry neither key, and `JournalEntry` decodes the rest
            // with `decode`: a throw there re-seeds the trip.
            let plain = JournalEntry(dayNumber: 3, date: phone.now, city: "Bangkok", line: "Old page",
                                     tags: [], hasPhoto: false, author: phone.role)
            if let data = try? JSONEncoder().encode(plain),
               var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                object.removeValue(forKey: "extraPhotoIDs")
                object.removeValue(forKey: "note")
                let stripped = try? JSONSerialization.data(withJSONObject: object)
                let back = stripped.flatMap { try? JSONDecoder().decode(JournalEntry.self, from: $0) }
                check("a page saved before extras existed still opens",
                      back?.line == "Old page" && back?.extraPhotoIDs == [] && back?.note == "")
            }

            // The store holds the page's limits, not the composer.
            phone.save(entry: JournalEntry(dayNumber: 30, date: phone.now, city: "Hội An",
                                           line: String(repeating: "a", count: 200), tags: [],
                                           hasPhoto: true, photoID: nil, author: phone.role,
                                           extraPhotoIDs: ["x1", "x2", "x3"],
                                           note: "  " + String(repeating: "n", count: 400) + "  "))
            let saved = phone.myEntries.first { $0.dayNumber == 30 }
            check("a page with only extra photographs gets a main one",
                  saved?.photoID == "x1" && saved?.extraPhotoIDs == ["x2", "x3"] && saved?.hasPhoto == true,
                  "\(saved?.allPhotoIDs ?? [])")
            check("and the line and note are held to what the page has room for",
                  saved?.line.count == JournalEntry.lineLimit && saved?.note.count == JournalEntry.noteLimit
                      && saved?.note.first == "n")
            check("every photograph on a page is kept from the prune",
                  Set(["x1", "x2", "x3"]).isSubset(of: phone.referencedPhotoIDs))
            phone.save(entry: JournalEntry(dayNumber: 31, date: phone.now, city: "Hội An", line: "Five",
                                           tags: [], hasPhoto: true, photoID: "y0", author: phone.role,
                                           extraPhotoIDs: ["y1", "y2", "y3", "y4"]))
            check("and a page holds three at most",
                  phone.myEntries.first { $0.dayNumber == 31 }?.allPhotoIDs == ["y0", "y1", "y2"])

            // The shelf half: a closed trip's book prints from these.
            phone.closeTrip()
            phone.beginNextTrip()
            check("and still kept once the trip is on the shelf",
                  Set(["x2", "x3", "y2"]).isSubset(of: phone.referencedPhotoIDs))
            library.erase()

            for count in 0...4 {
                for note in [false, true] {
                    let layout = DaySpreadLayout(photoCount: count, hasNote: note)
                    let expected: DaySpreadLayout.Photos = count == 0 ? .quiet
                        : count == 1 ? .single : .contact(count: min(count, 3))
                    check("a page of \(count) photographs\(note ? " and a note" : "") has one layout",
                          layout.photos == expected && layout.hasNote == note)
                }
            }
            // A photograph a third of the page wide needs a third of the pixels.
            let small = PhotoMeasurement(id: UUID(), dayNumber: 4, pixels: 1_000,
                                         printedFraction: DaySpreadLayout.contactSmallFraction)
            let full = PhotoMeasurement(id: UUID(), dayNumber: 4, pixels: 1_000)
            check("a small photograph is measured at the size it prints",
                  !small.isSoft(on: BookSpec()) && full.isSoft(on: BookSpec()),
                  "\(small.dpi(on: BookSpec())) vs \(full.dpi(on: BookSpec())) dpi")

            let tagger = TripStore(storeKey: nil, snapshot: store.snapshot,
                                   ritual: SilentRitualScheduler(),
                                   library: TripLibrary(key: "dithoi.library.checks-tags"))
            tagger.addTag("  Monsoon ")
            tagger.addTag("monsoon")
            tagger.addTag("   ")
            check("a tag of their own is kept once, as typed but lower-case",
                  tagger.customTags == ["monsoon"], "\(tagger.customTags)")
        }

        print("— a country, finished —")
        do {
            let phone = TripStore(storeKey: nil, snapshot: store.snapshot,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-country-done"))
            if phone.legs.count >= 2, let first = phone.legs.first {
                let start = Calendar.trip.startOfDay(for: phone.now)
                func moveTo(_ day: Int) {
                    if let date = Calendar.trip.date(byAdding: .day, value: -(day - 1), to: start) { phone.setStart(date) }
                }
                phone.save(entry: JournalEntry(dayNumber: first.startDay, date: phone.now, city: "x",
                                               line: "A night", tags: [], hasPhoto: false, author: phone.role))
                moveTo(first.endDay - 1)
                check("a country still going is not finished", phone.countryJustFinished == nil)
                moveTo(first.endDay)
                let done = phone.countryJustFinished
                check("the day after it ends, it is", done?.leg.id == first.id && (done?.nights ?? 0) > 0,
                      "\(done?.leg.country ?? "nothing")")
                check("and it points at its own opener",
                      done.map { phone.bookPlan.spreads[$0.spread].id == "leg-\(first.id)" } == true)
                phone.markCountryDone(first.id)
                check("and once seen, never again", phone.countryJustFinished == nil)
                moveTo(first.endDay + 4)
                check("nor days later", phone.countryJustFinished == nil)
            }
        }

        print("— the cover, against Lulu's own templates —")
        do {
            // Read off the five templates in Tools/LuluTemplates/, downloaded
            // from Lulu's cover service for this product. If Lulu changes the
            // product, these are the numbers that move, and this is where it
            // shows.
            let templates: [(pages: Int, spine: Double, width: Double, height: Double)] = [
                (24, 0.25, 19, 10.25), (84, 0.25, 19, 10.25), (140, 0.5, 19.25, 10.25),
                (300, 0.938, 19.688, 10.25), (500, 1.375, 20.125, 10.25)
            ]
            for template in templates {
                let cover = CoverSpec(pages: template.pages)
                check("a \(template.pages)-page cover is the size Lulu's template is",
                      cover.map { near($0.spine, template.spine, 0.001) && near($0.totalWidth, template.width, 0.001)
                          && near($0.totalHeight, template.height, 0.001) } == true,
                      cover.map { "\($0.totalWidth) × \($0.totalHeight), spine \($0.spine)" } ?? "none")
            }
            check("the table's overlapping rows are settled by the templates",
                  CoverSpec.spineWidth(pages: 84) == 0.25 && CoverSpec.spineWidth(pages: 86) == 0.5
                      && CoverSpec.spineWidth(pages: 140) == 0.5 && CoverSpec.spineWidth(pages: 142) == 0.625)
            let widths = stride(from: 24, to: 800, by: 2).compactMap(CoverSpec.spineWidth)
            check("every page count Lulu binds has a spine, and a thicker book never has a thinner one",
                  widths.count == (800 - 24) / 2 && zip(widths, widths.dropFirst()).allSatisfy { $0 <= $1 })
            check("and nothing outside it, nor the 800 the table can't agree on",
                  CoverSpec(pages: 22) == nil && CoverSpec(pages: 800) == nil && CoverSpec(pages: 802) == nil)

            if let cover = CoverSpec(pages: 132) {
                check("back, spine and front sit edge to edge inside the wrap",
                      near(cover.back.maxX, cover.spineBox.x, 1e-9) && near(cover.spineBox.maxX, cover.front.x, 1e-9)
                          && near(cover.front.maxX + CoverSpec.wrap, cover.totalWidth, 1e-9))
                check("the barcode box sits inside the back's safe area, against the spine side",
                      cover.barcode.x >= cover.backSafe.x && near(cover.barcode.maxX, cover.backSafe.maxX, 1e-9)
                          && near(cover.barcode.maxY, cover.backSafe.maxY, 1e-9))
                check("and the back's artwork never reaches it",
                      cover.backArtwork.maxY < cover.barcode.y)
                check("a half-inch spine carries type, inset from both boards",
                      cover.spineTypeArea.map { $0.x > cover.spineBox.x && $0.maxX < cover.spineBox.maxX } == true)
            }
            check("a quarter-inch spine carries none", CoverSpec(pages: 60)?.spineTypeArea == nil)
            check("and the size reads the way the template prints it",
                  CoverSpec(pages: 140)?.sizeLabel == "19.25 × 10.25 in · spine 0.5 in",
                  CoverSpec(pages: 140)?.sizeLabel ?? "")
        }

        print("— the book is built once, and never stale —")
        do {
            let phone = TripStore(storeKey: nil, snapshot: store.snapshot,
                                  ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-book-cache"))
            // Reading is free once it's built: Today, the composer and every
            // spread of the preview read the plan, many times a pass.
            _ = phone.bookPlan
            let before = phone.bookPlanBuilds
            for _ in 0..<50 { _ = phone.bookPlan; _ = phone.countryJustFinished }
            check("reading the book fifty times builds it no more",
                  phone.bookPlanBuilds == before, "\(phone.bookPlanBuilds - before) builds")
            let day = phone.dayNumber + 1
            _ = phone.bookPage(forDay: day)
            let afterPage = phone.bookPlanBuilds
            for _ in 0..<50 { _ = phone.bookPage(forDay: day) }
            check("and the composer's page number, asked on every keystroke, is built once",
                  phone.bookPlanBuilds == afterPage)

            // The other half: every edit the book is made of drops the cache.
            // A plan that outlived its inputs would print last week's book.
            func fresh(_ label: String) {
                check("the cached book matches a fresh one after \(label)",
                      phone.bookPlan == phone.freshBookPlan(),
                      "\(phone.bookPlan.dayCountInBook) nights cached vs \(phone.freshBookPlan().dayCountInBook) fresh")
            }
            phone.save(entry: JournalEntry(dayNumber: 2, date: phone.now, city: "Bangkok", line: "Added",
                                           tags: [], hasPhoto: false, author: phone.role))
            fresh("a page is written")
            let page = phone.bookPage(forDay: 2)
            check("and the page number moves with it",
                  page != nil && page == phone.bookPlan.firstPage(
                      ofSpread: BookSpread.day(entryID: phone.myEntries.first { $0.dayNumber == 2 }!.id).id))
            phone.deleteEntry(day: 2)
            fresh("a page is taken out")
            let moment = phone.addMoment(note: "Cached?")
            fresh("a moment is kept")
            if let moment {
                var edited = moment
                edited.note = "Edited"
                phone.updateMoment(edited)
                fresh("a moment is edited")
                phone.deleteMoment(moment.id)
                fresh("a moment is deleted")
            }
            if let segment = phone.itinerary.allSegments.first {
                phone.setNights(segment.nights + 3, forSegment: segment.id)
                fresh("a stop is lengthened")
            }
            if let index = phone.stamps.firstIndex(where: { !$0.earned }) {
                phone.stamps[index].earnedOn = phone.now
                fresh("a stamp is earned")
            }
            phone.features.volumes = 2
            fresh("the book is cut in two")
            phone.features.stamps.toggle()
            fresh("the stamps are switched")
            phone.role = phone.role.other
            fresh("the phone changes hands")
            phone.features.printedBooks = false
            check("and a book switched off is empty", phone.bookPlan == .empty)
        }

        print("— the day page holds whatever the store accepts —")
        do {
            // The book's serif, as `Font.system(design: .serif)` resolves it.
            func serif(_ size: CGFloat) -> CTFont {
                let base = NSFont.systemFont(ofSize: size)
                let descriptor = base.fontDescriptor.withDesign(.serif) ?? base.fontDescriptor
                return (NSFont(descriptor: descriptor, size: size) ?? base) as CTFont
            }
            // SwiftUI rounds every font to whole points (`TypeScale.points`), so
            // the sizes are rounded here too, at each scale the page is drawn at.
            func paragraph(_ text: String, size: Double, spacing: Double, unit: Double) -> NSAttributedString {
                let style = NSMutableParagraphStyle()
                style.lineSpacing = CGFloat(spacing * unit)
                style.lineBreakMode = .byWordWrapping
                return NSAttributedString(string: text, attributes: [
                    .font: serif(CGFloat((size * unit).rounded())),
                    .paragraphStyle: style
                ])
            }
            func height(_ text: NSAttributedString, width: Double) -> Double {
                let setter = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
                let size = CTFramesetterSuggestFrameSizeWithConstraints(
                    setter, CFRange(location: 0, length: 0), nil,
                    CGSize(width: width, height: .greatestFiniteMagnitude), nil)
                return Double(size.height)
            }
            // How tall the page's text is at a scale, in the page's units.
            func textHeight(line: String, note: String, scale: Double, unit: Double) -> Double {
                let width = DayTextPage.width * unit
                if note.isEmpty {
                    return height(paragraph(line, size: DayTextPage.lineAlone * scale,
                                            spacing: DayTextPage.lineAloneSpacing * scale, unit: unit),
                                  width: width) / unit
                }
                let top = height(paragraph(line, size: DayTextPage.lineWithNote * scale,
                                           spacing: DayTextPage.lineWithNoteSpacing * scale, unit: unit), width: width)
                let bottom = height(paragraph(note, size: DayTextPage.note * scale,
                                              spacing: DayTextPage.noteSpacing * scale, unit: unit), width: width)
                return (top + bottom) / unit + DayTextPage.lineToNote * scale
            }

            // The worst the store lets onto a page: every limit reached, in the
            // widest letters, as one word no line can break, as words, and as
            // emoji — a grapheme each, so 120 of them is a legal line.
            let line = JournalEntry.lineLimit, note = JournalEntry.noteLimit
            let worst: [(String, String, String)] = [
                ("Ws", String(repeating: "W", count: line), String(repeating: "W", count: note)),
                ("one unbroken word", String(repeating: "m", count: line), String(repeating: "m", count: note)),
                ("wide words", String(String(repeating: "MWMW ", count: 30).prefix(line)),
                 String(String(repeating: "MWMW ", count: 60).prefix(note))),
                ("emoji", String(repeating: "🏝", count: line), String(repeating: "🏝", count: note))
            ]
            // Drawn at print size (an 8.5-inch page, 612 points) and at the
            // size the preview draws a page on a phone. Rounding to whole
            // points means a small page is not just a scaled big one.
            let units: [(String, Double)] = [("print", 612 / DayTextPage.side), ("phone", 190 / DayTextPage.side), ("small phone", 160 / DayTextPage.side)]
            let smallest = DayTextPage.scales.last ?? 1
            for (name, lineText, noteText) in worst {
                for (where_, unit) in units {
                    let alone = textHeight(line: lineText, note: "", scale: smallest, unit: unit)
                    check("the longest line in \(name) fits the page at its smallest size, \(where_)",
                          alone <= DayTextPage.textHeight(hasNote: false),
                          "\(Int(alone)) of \(Int(DayTextPage.textHeight(hasNote: false)))")
                    let both = textHeight(line: lineText, note: noteText, scale: smallest, unit: unit)
                    check("and with the longest note under it, \(where_)",
                          both <= DayTextPage.textHeight(hasNote: true),
                          "\(Int(both)) of \(Int(DayTextPage.textHeight(hasNote: true)))")
                    // A day with an occasion gives a line to it.
                    check("and both still fit under an occasion, \(where_)",
                          alone <= DayTextPage.textHeight(hasNote: false, hasOccasion: true)
                              && both <= DayTextPage.textHeight(hasNote: true, hasOccasion: true),
                          "\(Int(alone)) of \(Int(DayTextPage.textHeight(hasNote: false, hasOccasion: true))), \(Int(both)) of \(Int(DayTextPage.textHeight(hasNote: true, hasOccasion: true)))")
                }
            }
            // And an ordinary page is set at full size, not shrunk to be safe.
            let ordinary = textHeight(line: "Got lost twice, ate well three times.", note: "",
                                      scale: 1, unit: 612 / DayTextPage.side)
            check("an ordinary line is set at the full size",
                  ordinary <= DayTextPage.textHeight(hasNote: false), "\(Int(ordinary))")
            // Size follows length: a short line is set larger than a long one
            // that fits, and never the other way round.
            let caps = (1...JournalEntry.lineLimit).map {
                DayTextPage.maxScale(forLine: String(repeating: "a", count: $0), hasNote: false)
            }
            check("a line is never set larger for being longer",
                  zip(caps, caps.dropFirst()).allSatisfy { $0 >= $1 } && caps.first! > caps.last!,
                  "\(Set(caps).sorted())")
            check("and every size the ladder reaches is one the page tries",
                  [DayTextPage.maxScale(forLine: "x", hasNote: false),
                   DayTextPage.maxScale(forLine: "x", hasNote: true)].allSatisfy(DayTextPage.scales.contains))
            check("and the smallest size is still the one proven above",
                  DayTextPage.scales(forLine: String(repeating: "W", count: line), hasNote: false).last
                      == DayTextPage.scales.last)
            // An ordinary line at each step's limit fits at that step's size,
            // so a short line really is set large rather than falling back.
            let prose = String(repeating: "Rain all day and noodles by the river, then the night bus north. ", count: 3)
            let ordinaryNote = String(prose.prefix(100))
            for limit in [DayTextPage.shortLine, DayTextPage.mediumLine] {
                let text = String(prose.prefix(limit))
                let cap = DayTextPage.maxScale(forLine: text, hasNote: false)
                for (where_, unit) in units {
                    let height = textHeight(line: text, note: "", scale: cap, unit: unit)
                    check("a \(limit)-character line fits at \(cap)×, \(where_)",
                          height <= DayTextPage.textHeight(hasNote: false),
                          "\(Int(height)) of \(Int(DayTextPage.textHeight(hasNote: false)))")
                    check("and under an occasion, \(where_)",
                          height <= DayTextPage.textHeight(hasNote: false, hasOccasion: true),
                          "\(Int(height)) of \(Int(DayTextPage.textHeight(hasNote: false, hasOccasion: true)))")
                }
            }
            let shortWithNote = String(prose.prefix(DayTextPage.shortLineWithNote))
            let noteCap = DayTextPage.maxScale(forLine: shortWithNote, hasNote: true)
            for (where_, unit) in units {
                let height = textHeight(line: shortWithNote, note: ordinaryNote, scale: noteCap, unit: unit)
                check("and a short line over an ordinary note fits at \(noteCap)×, \(where_)",
                      height <= DayTextPage.textHeight(hasNote: true, hasOccasion: true),
                      "\(Int(height)) of \(Int(DayTextPage.textHeight(hasNote: true, hasOccasion: true)))")
            }
            // A short group of moments on an opener fits its band: two at the
            // note limit in words, or one beside its thumbnail.
            let opener = String(prose.prefix(OpenerMoments.noteLimit))
            for (where_, unit) in units {
                let words = height(paragraph(opener, size: OpenerMoments.note, spacing: OpenerMoments.noteSpacing,
                                             unit: unit), width: OpenerMoments.width * unit) / unit
                let two = (words + OpenerMoments.caption) * 2 + OpenerMoments.tileGap
                check("two moments at the limit fit an opener, \(where_)",
                      two <= OpenerMoments.band, "\(Int(two)) of \(Int(OpenerMoments.band))")
                let beside = height(paragraph(opener, size: OpenerMoments.note, spacing: OpenerMoments.noteSpacing,
                                              unit: unit),
                                    width: (OpenerMoments.width - OpenerMoments.thumb - OpenerMoments.thumbGap) * unit) / unit
                let photographed = max(OpenerMoments.thumb, beside + OpenerMoments.caption)
                check("and one beside its photograph, \(where_)",
                      photographed <= OpenerMoments.band, "\(Int(photographed)) of \(Int(OpenerMoments.band))")
            }
            check("the box and everything around it fill the page exactly",
                  DayTextPage.headingLine + DayTextPage.ruleAbovePlain + DayTextPage.mark + DayTextPage.ruleBelowPlain
                      + DayTextPage.textHeight(hasNote: false) + DayTextPage.footerGap + DayTextPage.footer
                      == DayTextPage.side - DayTextPage.margin * 2)
            check("and with an occasion line too",
                  DayTextPage.headingLine + DayTextPage.occasionLine + DayTextPage.ruleAboveWithNote + DayTextPage.mark
                      + DayTextPage.ruleBelowWithNote + DayTextPage.textHeight(hasNote: true, hasOccasion: true)
                      + DayTextPage.footerGap + DayTextPage.footer
                      == DayTextPage.side - DayTextPage.margin * 2)
            // The mark replaced a 1-unit rule and paid for its extra height
            // out of the gaps around it. The box the proofs above measure
            // against must be exactly the box it was.
            check("the trip mark took nothing from the text box",
                  DayTextPage.textHeight(hasNote: false) == 177
                      && DayTextPage.textHeight(hasNote: true) == 191
                      && DayTextPage.textHeight(hasNote: false, hasOccasion: true) == 162
                      && DayTextPage.textHeight(hasNote: true, hasOccasion: true) == 176,
                  "\(DayTextPage.textHeight(hasNote: false)), \(DayTextPage.textHeight(hasNote: true))")
        }

        print("— every spread lands in exactly one volume —")
        do {
            // `pagesPerVolume` used to be arithmetic over counters while the
            // export wrote one file whatever the count. Volumes are real
            // spreads now, so the check is the accounting identity over them:
            // every day of the book is in exactly one volume, in order, and
            // each volume is a book a printer will bind.
            func bodyIDs(_ spreads: [BookSpread]) -> [String] {
                spreads.compactMap { spread in
                    switch spread {
                    case .countryOpener, .day: return spread.id
                    default: return nil
                    }
                }
            }
            for volumes in [1, 2, 3] {
                for withStamps in [true, false] {
                    let plan = BookPlan.build(entries: store.myEntries, legs: store.legs,
                                              stamps: store.stamps, volumes: volumes,
                                              includeStamps: withStamps)
                    let counted = 3 + plan.contentsSpreadCount + plan.countryOpenerCount + plan.dayCountInBook
                        + plan.momentSpreadCount + plan.endmatterCount + plan.notesSpreadCount
                    check("every spread is one of the kinds the book counts",
                          counted == plan.spreads.count,
                          "\(volumes) vol, stamps \(withStamps): counted \(counted) of \(plan.spreads.count)")
                    check("the volumes hold the whole book, in order, once",
                          plan.volumeSpreads.flatMap(bodyIDs) == bodyIDs(plan.spreads),
                          "\(volumes) vol")
                    check("and each one opens and closes like a book, its contents included",
                          plan.volumeSpreads.allSatisfy {
                              Array($0.prefix(3)) == [.opening, .title, .contents(page: 0)] && $0.last == .closing
                          })
                    // Each file is numbered from its own page 1, so each prints
                    // its own contents: a section's first page has to be the
                    // spread it names, in that volume.
                    check("and each volume's contents point into that volume",
                          zip(plan.volumeSpreads, plan.volumeSections).allSatisfy { spreads, sections in
                              BookPlan.contentsRows(sections).allSatisfy { section in
                                  let index = section.firstPage / 2
                                  guard spreads.indices.contains(index) else { return false }
                                  switch spreads[index] {
                                  case .countryOpener(_, let country, _, _, _, _, _, _, _):
                                      return section.title.hasPrefix(country)
                                  case .stamps: return section.title == "The stamps"
                                  case .wholeTrip: return section.title == "The whole trip"
                                  // A volume can open partway through a country:
                                  // its first row is that country, continued.
                                  case .day(let id):
                                      guard let day = store.myEntries.first(where: { $0.id == id })?.dayNumber else { return false }
                                      let leg = store.legs.firstIndex { day >= $0.startDay && ($0.id == store.legs.last?.id || day < $0.endDay) }
                                      return leg.map { section.title.hasPrefix(store.legs[$0].country) } ?? section.title.hasPrefix("Elsewhere")
                                  case .moments: return section.title == "Before we left" || section.title.hasPrefix("Elsewhere")
                                  default: return false
                                  }
                              }
                          }, "\(volumes) vol")
                    // A volume that opens partway through a country says so,
                    // and no other section does.
                    check("a country a volume opens partway through is listed as continued, and only then",
                          zip(plan.volumeSpreads, plan.volumeSections).allSatisfy { spreads, sections in
                              BookPlan.contentsRows(sections).allSatisfy { section in
                                  let midCountry: Bool
                                  switch spreads[section.firstPage / 2] {
                                  case .day, .moments:
                                      midCountry = !section.title.hasPrefix("Elsewhere") && section.title != "Before we left"
                                  default:
                                      midCountry = false
                                  }
                                  return midCountry == section.title.hasSuffix(", continued")
                              }
                          }, "\(volumes) vol: \(plan.volumeSections.map { $0.map(\.title) })")
                    check("and their sections never overlap, and end where the content does",
                          zip(plan.volumeSpreads, plan.volumeSections).allSatisfy { spreads, sections in
                              let notes = spreads.filter { if case .notes = $0 { return true }; return false }.count
                              return zip(sections, sections.dropFirst()).allSatisfy { $0.lastPage < $1.firstPage }
                                  && sections.last?.lastPage == BookPlan.leftPage(ofSpreadAt: spreads.count - 1 - notes) - 1
                          })
                    check("and each one is bindable",
                          plan.pagesPerVolume.allSatisfy {
                              $0 >= plan.spec.minimumPages && $0.isMultiple(of: 2)
                          }, "\(plan.pagesPerVolume)")
                    check("and the back of the book is in the last volume alone",
                          plan.volumeSpreads.dropLast().allSatisfy { volume in
                              !volume.contains {
                                  switch $0 {
                                  case .stamps, .meetingPlaces, .wholeTrip: return true
                                  default: return false
                                  }
                              }
                          })
                    check("and no volume ends on a country with none of its days",
                          plan.volumeSpreads.allSatisfy { volume in
                              guard let last = bodyIDs(volume).last else { return true }
                              return !last.hasPrefix("leg-")
                          })
                }
            }
        }

        print("— a country entered twice —")
        do {
            // Thailand → Laos → Thailand. An ordinary route, and the one shape
            // that breaks anything keyed off "*the* leg for this country":
            // `spent(inCountry:)` found the first Thai leg and `perDayByCountry`
            // emitted a row per leg, so the money screen drew two Thailand rows
            // each showing every baht spent in Thailand, under two different day
            // counts — and the per-day comparison then found Thailand both
            // cheapest and dearest and suppressed itself.
            var snapshot = CheckTrip.snapshot()
            snapshot.itinerary = ItineraryDocument(legs: [
                Leg(country: "Thailand", currency: .thb, segments: [
                    Segment(title: "Bangkok", startDay: 1, endDay: 8)
                ]),
                Leg(country: "Laos", currency: .thb, segments: [
                    Segment(title: "Luang Prabang", startDay: 8, endDay: 15)
                ]),
                Leg(country: "Thailand", currency: .thb, segments: [
                    Segment(title: "Chiang Mai", startDay: 15, endDay: 22)
                ])
            ])
            snapshot.expenses = [
                Expense(date: snapshot.start, amount: 3_000, currency: .thb,
                        payer: .one, split: .evenly, note: "guesthouse", country: "Thailand"),
                Expense(date: Calendar.trip.date(byAdding: .day, value: 16, to: snapshot.start)!,
                        amount: 1_000, currency: .thb,
                        payer: .one, split: .evenly, note: "noodles", country: "Thailand")
            ]
            let twice = TripStore(storeKey: nil, snapshot: snapshot,
                                  clock: { Calendar.trip.date(byAdding: .day, value: 20, to: snapshot.start)! },
                                  ritual: SilentRitualScheduler())

            check("a country visited twice is one country",
                  twice.countries.map(\.name) == ["Thailand", "Laos"],
                  "\(twice.countries.map(\.name))")
            check("and keeps both its legs",
                  twice.legs(inCountry: "Thailand").count == 2,
                  "\(twice.legs(inCountry: "Thailand").count)")
            check("its money is counted once, not once per leg",
                  near(twice.spent(inCountry: "Thailand")?.local ?? 0, 4_000, 0.5),
                  "got \(twice.spent(inCountry: "Thailand")?.local ?? -1)")
            let thai = twice.perDayByCountry.filter { $0.country == "Thailand" }
            check("and it gets one per-day row, not two",
                  thai.count == 1, "\(twice.perDayByCountry.map(\.country))")
            check("over the days of both visits",
                  thai.first?.days == twice.daysSpent(inCountry: "Thailand"),
                  "\(thai.first?.days ?? -1) against \(twice.daysSpent(inCountry: "Thailand"))")
        }

        print("— a reset spares the shelf —")
        do {
            // `closeTrip()` freezes a snapshot and leaves the live journal
            // alone, and does not send the app back through onboarding — so
            // "Empty this trip" is still one tap away, naming exactly the files
            // the book that was just shelved is made of. `resetTrip` used to
            // delete every photo the journal and the moments pointed at.
            var snapshot = CheckTrip.snapshot()
            snapshot.journal = [JournalEntry(dayNumber: 3, date: snapshot.start, city: "Bangkok",
                                             line: "the one with the fan", tags: [],
                                             hasPhoto: true, photoID: "shelved-page", author: .one)]
            snapshot.moments = [Moment(capturedAt: snapshot.start, dayNumber: 3, city: "Bangkok",
                                       note: "the noodle stall", hasPhoto: true,
                                       photoID: "shelved-moment")]
            // Real files, in the folder `PhotoStore` reads. The bug is about
            // what is left on disk, so asserting on `referencedPhotoIDs` would
            // pass against the broken version — the shelf still *names* the
            // photographs it no longer has.
            let photos = Storage.directory("Photos")
            for id in ["shelved-page", "shelved-moment", "loose"] {
                try? Data("jpeg".utf8).write(to: photos.appendingPathComponent("\(id).jpg"))
            }

            let library = TripLibrary(key: "dithoi.checks.shelf")
            library.erase()
            // A store with a key, because `pruneOrphanedPhotos()` refuses to
            // delete anything on a keyless one — that store is the shelf's
            // reader and has no business tidying the app's container. Storage
            // is pointed at the scratch suite, so this writes nowhere real.
            let closing = TripStore(storeKey: "dithoi.checks.reset", snapshot: snapshot,
                                    ritual: SilentRitualScheduler(), library: library)
            closing.closeTrip()
            check("closing keeps the pages it archived",
                  closing.referencedPhotoIDs.isSuperset(of: ["shelved-page", "shelved-moment"]),
                  "\(closing.referencedPhotoIDs.sorted())")

            // Throwing a trip away is `beginNextTrip(discarding:)`; on a trip
            // that was already shelved it must still leave the shelf's files.
            closing.beginNextTrip(discarding: true)
            // The live trip is empty, so anything surviving below is surviving
            // because the shelf still points at it — which is the whole point.
            check("and emptying the trip afterwards leaves the files alone",
                  PhotoStore.shared.exists("shelved-page") && PhotoStore.shared.exists("shelved-moment"),
                  "\(PhotoStore.shared.storedIDs.sorted())")
            check("while still sweeping up what nothing points at",
                  !PhotoStore.shared.exists("loose"))
            check("and the trip itself really is empty",
                  closing.journal.isEmpty && closing.moments.isEmpty && !closing.hasOpened)
            library.erase()
            PhotoStore.shared.eraseAll()
            Storage.defaults.removeObject(forKey: "dithoi.checks.reset")
        }

        print("— an edit is all of it or none of it —")
        section: do {
            let store = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                  ritual: SilentRitualScheduler())
            guard let target = store.stamps.live.first(where: { !$0.earned }) else {
                check("a fixture with an unearned waypoint", false); break section
            }
            let originalCode = target.code
            let draft = store.startLetter(title: "for the last stop",
                                          condition: .stamp(originalCode))
            // A good code and an empty city. It used to write the code and
            // re-key the drafts before the city's guard turned it down, then
            // return false without ever reaching `updatedAt` — so the change
            // was invisible to the merge and the other phone handed the old
            // code straight back, over a letter now pointing elsewhere.
            let accepted = store.updateWaypoint(target.id, code: "ZZZ", city: "   ")
            let after = store.stamps.first { $0.id == target.id }
            check("a refused edit is refused", accepted == false)
            check("and changes nothing",
                  after?.code == originalCode, "code is \(after?.code ?? "—")")
            check("and leaves the drafts keyed where they were",
                  store.letters.first { $0.id == draft.id }?.condition == .stamp(originalCode),
                  "\(store.letters.first { $0.id == draft.id }?.condition.summary ?? "—")")
            check("while a whole edit still lands",
                  store.updateWaypoint(target.id, code: "ZZZ", city: "Somewhere")
                      && store.stamps.first { $0.id == target.id }?.code == "ZZZ")
        }

        print("— derived ids are stable —")
        do {
            // A `BookSection` used to carry a stored UUID minted inside
            // `BookPlan.build`, which is derived and rebuilt on every read — so
            // the contents list had new identity every pass and nothing could
            // be compared against it. The same reason `Silence.id` is its span.
            // Built twice. `bookPlan` is cached, and read twice it is one book
            // compared with itself.
            let first = store.freshBookPlan()
            let second = store.freshBookPlan()
            check("two builds of one book agree on their sections",
                  !first.sections.isEmpty && first.sections.map(\.id) == second.sections.map(\.id),
                  "\(first.sections.map(\.id))")
            check("and the ids tell the sections apart",
                  Set(first.sections.map(\.id)).count == first.sections.count)
            check("and the spreads too",
                  first.spreads.map(\.id) == second.spreads.map(\.id))
        }

        print("— one way to split a stop's title —")
        do {
            // Nine places split on `" · "` and only one of them trimmed, so a
            // title typed with irregular spacing resolved in the app and not in
            // the book.
            let ragged = Segment(title: "Ayutthaya ·  Pai ", startDay: 1, endDay: 5)
            check("a raggedly-typed title still names two places",
                  ragged.places == ["Ayutthaya", "Pai"], "\(ragged.places)")
            check("and the first of them is the headline",
                  ragged.primaryPlace == "Ayutthaya", ragged.primaryPlace)
            check("and both are findable by name",
                  ragged.names(city: "Pai") && ragged.names(city: "Ayutthaya"))
            check("but a substring isn't a name",
                  !Segment(title: "Ha Long Bay", startDay: 1, endDay: 2).names(city: "Ha Long"))
            check("and a stop nobody named answers nothing",
                  Segment(title: "  ", startDay: 1, endDay: 2).places.isEmpty)

            // A second ragged stop with no waypoint on it, so the assertions
            // below can't be satisfied by a `Stamp.city` that happens to carry
            // the same string. Everything about "Railay" comes from the title.
            let alsoRagged = Segment(title: "Krabi ·  Railay ", startDay: 5, endDay: 9)
            var snapshot = CheckTrip.snapshot()
            snapshot.itinerary = ItineraryDocument(legs: [
                Leg(country: "Thailand", currency: .thb, segments: [ragged, alsoRagged])
            ])
            snapshot.stamps = [Stamp(code: "PAI", city: "Pai", index: 1,
                                     arrivalNote: "", segmentID: nil)]
            let store = TripStore(storeKey: nil, snapshot: snapshot,
                                  ritual: SilentRitualScheduler())
            // `segment(namingCity:)` only, not `segment(for:)`: the latter
            // prefers the stored id, and `backfillWaypointJoins()` will have
            // attached one — so it would answer correctly even with the name
            // match broken.
            check("the app finds a stop by a name in its title",
                  store.segment(namingCity: "Railay")?.id == alsoRagged.id)
            check("the letters know that place is still on the trip",
                  store.letterMoment.knownPlaces.contains("Railay"),
                  "\(store.letterMoment.knownPlaces.sorted())")
            // The book attributes a waypoint with no join by the names its
            // stops carry, which has to be the same list.
            let plan = BookPlan.build(
                entries: [JournalEntry(dayNumber: 2, date: snapshot.start, city: "Pai",
                                       line: "x", tags: [], hasPhoto: false, author: .one)],
                legs: store.legs,
                stamps: [Stamp(code: "PAI", city: "Pai", index: 1,
                               earnedOn: snapshot.start, arrivalNote: "")])
            let openers = plan.spreads.compactMap { spread -> Int? in
                if case .countryOpener(_, _, _, let stamps, _, _, _, _, _) = spread { return stamps }
                return nil
            }
            check("and so does the book", openers == [1], "\(openers)")
        }

        print("— a city can be visited twice; a code can't be —")
        do {
            // The code is the letter's address, so two stops can't share one.
            // The friction was never the rule — it was being refused *after*
            // typing the obvious answer — so a repeat visit is offered a code
            // derived from the first one's, and the note says whose it is.
            var snapshot = CheckTrip.snapshot()
            snapshot.itinerary = ItineraryDocument(legs: [
                Leg(country: "Thailand", currency: .thb, segments: [
                    Segment(title: "Bangkok", startDay: 1, endDay: 4),
                    Segment(title: "Chiang Mai", startDay: 4, endDay: 8),
                    // The way home. An ordinary route, and the whole point.
                    Segment(title: "Bangkok", startDay: 8, endDay: 11),
                    Segment(title: "Hội An", startDay: 11, endDay: 14),
                ])
            ])
            snapshot.stamps = []
            snapshot.letters = []
            let store = TripStore(storeKey: nil, snapshot: snapshot,
                                  ritual: SilentRitualScheduler())
            let stops = store.legs[0].segments

            check("a city nobody has stamped is offered its own letters",
                  store.suggestedCode(forCity: "Bangkok") == "BAN",
                  store.suggestedCode(forCity: "Bangkok"))
            store.addWaypoint(code: "BKK", city: "Bangkok", arrivalNote: "",
                              toSegment: stops[0].id)

            check("and the code it was actually given is taken",
                  !store.codeIsAvailable("BKK"))
            check("so the second Bangkok is offered the first one's code and a digit",
                  store.suggestedCode(forCity: "Bangkok") == "BKK2",
                  store.suggestedCode(forCity: "Bangkok"))
            check("which the app will accept", store.codeIsAvailable("BKK2"))

            // The note names the first visit, so `BKK2` isn't a label with no
            // story. It has to be found by city, not by code.
            check("and the first visit is findable by its city",
                  store.waypoint(forCity: "Bangkok")?.code == "BKK",
                  store.waypoint(forCity: "Bangkok")?.code ?? "—")
            check("however it was typed",
                  store.waypoint(forCity: "  bangkok ")?.code == "BKK")

            store.addWaypoint(code: "BKK2", city: "Bangkok", arrivalNote: "",
                              toSegment: stops[2].id)
            check("two visits to one city are two stamps",
                  store.orderedStamps.filter { $0.city == "Bangkok" }.count == 2)
            check("and a third would be offered the next digit",
                  store.suggestedCode(forCity: "Bangkok") == "BKK3",
                  store.suggestedCode(forCity: "Bangkok"))

            // The code prints inside a circle in a bound book, so it is letters
            // only — a city that isn't written in them still has to answer.
            check("a diacritic doesn't reach the code",
                  store.suggestedCode(forCity: "Hội An") == "HOI",
                  store.suggestedCode(forCity: "Hội An"))
            check("and a name too short to cut isn't guessed at",
                  store.suggestedCode(forCity: "Y").isEmpty)
            check("nor is a blank one", store.suggestedCode(forCity: "  ").isEmpty)
            check("every suggestion it makes is one it would accept",
                  ["Bangkok", "Chiang Mai", "Hội An", "Krabi"]
                      .map { store.suggestedCode(forCity: $0) }
                      .allSatisfy { $0.isEmpty || store.codeIsAvailable($0) })

            // A stop and its stamp are made in one sheet now, so the stop has
            // to come back from the store to hang the stamp off.
            let made = store.addSegment(title: "Pai", nights: 3, toLeg: store.legs[0].id)
            check("adding a stop hands it back", made != nil)
            check("and hands back the days it has after the reflow, not before",
                  made.map { store.legs[0].segments.contains($0) } == true)
            check("so a stamp can be hung off it in the same breath",
                  made.flatMap {
                      store.addWaypoint(code: "PAI", city: "Pai", arrivalNote: "",
                                        toSegment: $0.id)
                  } != nil)
        }

        print("— papers are not on the wire —")
        do {
            // The structural half of the promise, and the companion to the
            // moment check above. `TravelDocument.fields` holds passport
            // numbers; without `updatedAt` the type cannot conform to
            // `SyncableRecord`, so it cannot be `merged(with:)`, so nobody can
            // union it into a `SyncPayload` without first adding the field
            // here, in the open, on purpose. The pinned payload array further
            // down is the other end of the same rope.
            let telltale = telltaleFields(of: TravelDocument(title: "Passport"))
            check("a document has nothing to merge with, and no read receipt", telltale.isEmpty, "\(telltale)")

            // A dropped key must cost a field and never the trip. The
            // synthesized decode requires every key, and one missing key throws
            // out of `TripSnapshot`'s `decodeIfPresent([TravelDocument])`,
            // which `TripSnapshot.decode` swallows with `try?` — so the whole
            // trip reads as unreadable and the store starts a fresh one over
            // the top of it.
            let full = TravelDocument(title: "Passport", subtitle: "The photo page",
                                      badge: "PASSPORT", owner: .one,
                                      fields: [DocumentField(label: "Number", value: "NX4419 882")])
            let encoded = (try? JSONEncoder().encode(full)) ?? Data()
            let object = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any] ?? [:]
            check("it encodes something to strip", !object.isEmpty)
            let survives = object.keys.sorted().allSatisfy { key in
                var stripped = object
                stripped.removeValue(forKey: key)
                let short = (try? JSONSerialization.data(withJSONObject: stripped)) ?? Data()
                return (try? JSONDecoder().decode(TravelDocument.self, from: short)) != nil
            }
            check("and decodes with any one field missing", survives, "\(object.keys.sorted())")
        }

        print("— a closed trip carries no passport number —")
        do {
            let closing = TripStore(storeKey: "dithoi.trip.checks-papers",
                                    snapshot: CheckTrip.snapshot(),
                                    ritual: SilentRitualScheduler(),
                                    library: TripLibrary(key: "dithoi.library.checks-papers"))
            let before = closing.documents
            check("the trip arrives carrying numbers",
                  before.contains { $0.holdsAnything }, "\(before.count) documents")
            let labelsBefore = before.flatMap { $0.fields.map(\.label) }

            // Asked of the store, so the dialog and the deletion cannot
            // disagree — the `adoptionDiscardsLetters(becoming:)` shape.
            let loss = closing.papersLostOnClose
            check("and says what closing will cost before it does it",
                  loss?.documents == before.filter(\.holdsAnything).count,
                  "\(String(describing: loss))")

            closing.closeTrip()

            check("closing clears every value",
                  closing.documents.allSatisfy { !$0.holdsAnything },
                  "\(closing.documents.filter(\.holdsAnything).map(\.title))")
            // The rows and their labels survive, which is what lets the screen
            // say it was emptied rather than the document vanishing and the
            // shelf's "every screen reopens" promise failing in silence.
            check("and keeps the rows",
                  closing.documents.count == before.count, "\(closing.documents.count)")
            check("and the labels on them",
                  closing.documents.flatMap { $0.fields.map(\.label) } == labelsBefore)

            // The shelved copy is the one that matters: it is what a reopened
            // trip is decoded from, and it is what stays on the phone for good.
            let shelved = closing.library.shelf.compactMap { TripSnapshot.decode($0.snapshot) }
            check("and the copy on the shelf carries none either",
                  shelved.allSatisfy { $0.documents.allSatisfy { !$0.holdsAnything } },
                  "\(shelved.count) shelved")
            check("with nothing left to lose by closing again",
                  closing.papersLostOnClose == nil,
                  "\(String(describing: closing.papersLostOnClose))")

            // The dialog that reports all of the above puts the trip's name in
            // a sentence, and a blank trip has none — which drew "Close ?", a
            // bare question mark where the name goes. The same shape as the
            // meeting point's ". Agreed at 00:53.", and only a screenshot
            // showed it.
            closing.tripName = ""
            check("a trip with no name still reads as one",
                  closing.displayName == "this trip", closing.displayName)
            closing.tripName = "  "
            check("and whitespace is not a name either",
                  closing.displayName == "this trip", closing.displayName)
            closing.tripName = "Thailand"
            check("and one that has a name keeps it",
                  closing.displayName == "Thailand", closing.displayName)

            // The same question asked of a trip nothing has open. `displayName`
            // lives on the store, and the shelf's archived rows never reach one
            // — they read a frozen `TripSummary`. So the spine of a trip that
            // was never named drew " · 2026", with the accessibility label
            // reading ", 2026, archived" underneath it.
            var frozen = closing.summary
            check("a summary of a named trip says its name",
                  frozen.displayName == "Thailand", frozen.displayName)
            check("and its spine carries the year",
                  frozen.spine == "Thailand · \(frozen.year)", frozen.spine)
            frozen.name = ""
            check("a summary of an unnamed one reads as one",
                  frozen.displayName == "this trip", frozen.displayName)
            check("and its spine never starts with the separator",
                  frozen.spine == "this trip · \(frozen.year)", frozen.spine)
            frozen.name = "  "
            check("whitespace is not a name here either",
                  frozen.displayName == "this trip", frozen.displayName)

            Storage.forget("dithoi.trip.checks-papers")
            Storage.forget("dithoi.library.checks-papers")
        }

        print("— a scan nothing names is not kept —")
        do {
            // Its own folder inside the scratch container and its own Keychain
            // account, so this never touches the app's real scans or the key
            // they are sealed with. Same shape as the vault's key checks above.
            let crypto = DocumentCrypto(service: "com.lovedones.dithoi.checks",
                                        account: "scans-\(UUID().uuidString)")
            defer { crypto.discardKey() }
            let vault = ScanVault(directoryName: "checks-scans-\(UUID().uuidString)",
                                  crypto: crypto)
            defer { vault.eraseAll() }

            let kept = UUID()
            let dropped = UUID()
            for index in 0..<3 {
                _ = try? vault.write(Data("kept \(index)".utf8), for: kept, at: index)
            }
            for index in 0..<2 {
                _ = try? vault.write(Data("dropped \(index)".utf8), for: dropped, at: index)
            }
            check("pages land under the document they belong to",
                  vault.pageCount(for: kept) == 3 && vault.pageCount(for: dropped) == 2,
                  "\(vault.pageCount(for: kept)) / \(vault.pageCount(for: dropped))")
            check("and open again",
                  {
                      guard case .data(let bytes) = vault.decrypted(vault.pageIDs(for: kept)[1])
                      else { return false }
                      return bytes == Data("kept 1".utf8)
                  }())

            let removed = vault.prune(keeping: [kept])
            check("a prune takes the document nothing names", removed == 2, "got \(removed)")
            check("and leaves the one it does", vault.pageCount(for: kept) == 3,
                  "\(vault.pageCount(for: kept))")
            check("a page that is gone reads as missing, not as unopenable",
                  {
                      if case .missing = vault.decrypted("\(dropped.uuidString)-000") { return true }
                      return false
                  }())

            // The guard that stops the shelf's reader store — which holds a
            // *different* trip's document ids — taking the live trip's scans
            // with it on the way past.
            let reader = TripStore(storeKey: nil, snapshot: CheckTrip.snapshot(),
                                   ritual: SilentRitualScheduler(),
                                   library: TripLibrary(key: "dithoi.library.checks-reader"))
            check("a store that cannot write prunes nothing",
                  reader.pruneOrphanedScans() == 0)

            // Deleting a document takes its pages with it. `deleteAll(for:)`
            // had no callers at all before there was a way to delete a row, so
            // every scan ever written stayed on the phone.
            let deleted = vault.deleteAll(for: kept)
            check("deleting a document takes its scans", deleted == 3, "got \(deleted)")
            check("and the folder is empty after it",
                  vault.pageCount(for: kept) == 0 && vault.pageCount(for: dropped) == 0)

            Storage.forget("dithoi.library.checks-reader")
        }

        print("— pages come back in the order they went in —")
        do {
            let crypto = DocumentCrypto(service: "com.lovedones.dithoi.checks",
                                        account: "order-\(UUID().uuidString)")
            defer { crypto.discardKey() }
            let vault = ScanVault(directoryName: "checks-order-\(UUID().uuidString)",
                                  crypto: crypto)
            defer { vault.eraseAll() }

            func read(_ document: UUID) -> [String] {
                vault.pageIDs(for: document).map { pageID in
                    guard case .data(let bytes) = vault.decrypted(pageID) else { return "?" }
                    return String(decoding: bytes, as: UTF8.self)
                }
            }

            let document = UUID()
            var wrote = true
            for index in 0..<12 {
                wrote = wrote && (try? vault.write(Data("page \(index)".utf8), for: document,
                                                   at: vault.nextIndex(for: document))) != nil
            }
            check("twelve pages write", wrote)
            check("and come back in order", read(document) == (0..<12).map { "page \($0)" },
                  "\(read(document))")

            // `nextIndex` is one past the highest, not the count. They agree
            // until something is removed from the middle, and then a count
            // collides with a name that already exists and overwrites it.
            check("and the next index is one past the last", vault.nextIndex(for: document) == 12,
                  "\(vault.nextIndex(for: document))")

            // The sort is on the parsed index, not on the filename, and this is
            // the case that tells the two apart. Inside the zero padding they
            // agree — "008" really does sort before "011" — so a check that
            // stopped at twelve pages would pass over a lexicographic sort and
            // prove nothing. Past it they diverge: "1000" sorts *before* "999",
            // because '1' < '9'.
            let deep = UUID()
            for index in [998, 999, 1000, 1001] {
                _ = try? vault.write(Data("page \(index)".utf8), for: deep, at: index)
            }
            check("and past the width of the padding, where a name-sort disagrees",
                  read(deep) == [998, 999, 1000, 1001].map { "page \($0)" }, "\(read(deep))")
            check("with the next index still one past the last",
                  vault.nextIndex(for: deep) == 1002, "\(vault.nextIndex(for: deep))")
        }

        print("— a count and the noun it governs —")
        do {
            // The bug: the number is a *word*, so nothing in the sentence makes
            // the noun agree with it, and both callers wrote the plural in.
            check("one is singular", Formatting.spelledCount(1, "day") == "One day",
                  Formatting.spelledCount(1, "day"))
            check("and everything else is not",
                  Formatting.spelledCount(2, "day") == "Two days",
                  Formatting.spelledCount(2, "day"))
            check("including nought", Formatting.spelledCount(0, "day") == "Zero days",
                  Formatting.spelledCount(0, "day"))
            check("hyphenated numbers keep their hyphen",
                  Formatting.spelledCount(61, "day") == "Sixty-one days",
                  Formatting.spelledCount(61, "day"))

            // The other half of the sentence the two copies disagreed about.
            check("a hundred still spells out",
                  !Formatting.spelledCount(100, "day").contains("100"),
                  Formatting.spelledCount(100, "day"))
            check("past it a numeral is kinder than a 38pt headline",
                  Formatting.spelledCount(101, "day") == "101 days",
                  Formatting.spelledCount(101, "day"))
            check("and the longest trip the store allows doesn't spell itself out",
                  Formatting.spelledCount(3_650, "day") == "3650 days",
                  Formatting.spelledCount(3_650, "day"))
            check("the numeral branch pluralises too",
                  Formatting.spelledCount(1, "day", spellingUpTo: 0) == "1 day",
                  Formatting.spelledCount(1, "day", spellingUpTo: 0))

            check("an irregular plural can be given",
                  Formatting.spelledCount(2, "penny", plural: "pence") == "Two pence",
                  Formatting.spelledCount(2, "penny", plural: "pence"))
            check("and is not used for one",
                  Formatting.spelledCount(1, "penny", plural: "pence") == "One penny",
                  Formatting.spelledCount(1, "penny", plural: "pence"))

            // Both headlines read `dayNumber`, which clamps to 1...dayCount, or
            // `dayCount`, which clamps to 1...3650. So every number either
            // screen can print, rather than the few somebody thought of.
            let disagreeing = (1...3_650).filter {
                !Formatting.spelledCount($0, "day").hasSuffix($0 == 1 ? " day" : " days")
            }
            check("the noun agrees on every day a trip can have", disagreeing.isEmpty,
                  "\(disagreeing.prefix(5))")
        }

        print("— the square the book gets —")
        do {
            // Landscape, the shape a phone is usually held in, and the one the
            // square page has to take a bite out of.
            let wide = PhotoCrop(sourceWidth: 4032, sourceHeight: 3024)
            check("zoom 1 takes the whole short edge", wide.side == 3024, "\(wide.side)")
            check("centred, so an uncropped landscape loses the same off each end",
                  wide.originX == 504 && wide.originY == 0,
                  "\(wide.originX), \(wide.originY)")
            check("and cannot pan up or down until it is zoomed", wide.maxOffsetY == 0)
            check("but can pan sideways", wide.maxOffsetX == 504, "\(wide.maxOffsetX)")

            // Portrait mirrors it. Written out rather than asserted by symmetry:
            // the axes are separate code and only one of them was ever wrong.
            let tall = PhotoCrop(sourceWidth: 3024, sourceHeight: 4032)
            check("portrait mirrors it", tall.side == 3024 && tall.originY == 504 && tall.originX == 0,
                  "\(tall.side) at \(tall.originX), \(tall.originY)")
            check("and pans up and down instead", tall.maxOffsetY == 504 && tall.maxOffsetX == 0)

            // The whole reason this is arithmetic in Model/ rather than gesture
            // handling in a view: a square that walks off the edge of the source
            // is invisible in a screenshot of a photograph big enough to hide it.
            let shovedRight = PhotoCrop(sourceWidth: 4032, sourceHeight: 3024,
                                        offsetX: 99_999).clamped()
            check("panning to the right extreme stops on the edge",
                  shovedRight.originX + shovedRight.side == 4032,
                  "\(shovedRight.originX + shovedRight.side)")
            let shovedLeft = PhotoCrop(sourceWidth: 4032, sourceHeight: 3024,
                                       offsetX: -99_999).clamped()
            check("and the left extreme stops on nought", shovedLeft.originX == 0,
                  "\(shovedLeft.originX)")

            check("zoom clamps up from below one",
                  PhotoCrop(sourceWidth: 4032, sourceHeight: 3024, zoom: 0.2).clamped().zoom == 1)
            check("and down from above the ceiling",
                  PhotoCrop(sourceWidth: 4032, sourceHeight: 3024, zoom: 40).clamped().zoom
                  == PhotoCrop.maxZoom)
            check("a NaN can't get in either",
                  PhotoCrop(sourceWidth: 4032, sourceHeight: 3024,
                            zoom: .nan, offsetX: .nan).clamped().isInsideSource)

            // A sweep, because the clamping is two limits derived from a third
            // number and the failure is one combination rather than one axis.
            var escaped: [String] = []
            for width in [4032.0, 3024.0, 1000.0, 1.0] {
                for height in [3024.0, 4032.0, 1000.0, 1.0] {
                    for zoom in [0.5, 1, 1.7, 3, 4, 9] as [Double] {
                        for offset in [-5000.0, -700, 0, 700, 5000] {
                            let crop = PhotoCrop(sourceWidth: width, sourceHeight: height,
                                                 zoom: zoom, offsetX: offset, offsetY: -offset)
                                .clamped()
                            if !crop.isInsideSource {
                                escaped.append("\(width)x\(height) z\(zoom) o\(offset)")
                            }
                        }
                    }
                }
            }
            check("and the square is inside the photograph at every zoom and offset",
                  escaped.isEmpty, "\(escaped.prefix(3))")

            // Zoom is pinned before the offsets, because the offset limits are
            // derived from `side` and `side` is derived from zoom. The other
            // order clamps against a zoom level about to be thrown away.
            let zoomedAndShoved = PhotoCrop(sourceWidth: 4032, sourceHeight: 3024,
                                            zoom: 2, offsetY: 9_999).clamped()
            check("zooming in opens the axis that had no room",
                  zoomedAndShoved.originY + zoomedAndShoved.side == 3024,
                  "\(zoomedAndShoved.originY + zoomedAndShoved.side)")

            let square = PhotoCrop(sourceWidth: 2475, sourceHeight: 2475)
            check("a source already square is untouched", square.isUntouched)
            check("and a landscape one is not",
                  !PhotoCrop(sourceWidth: 4032, sourceHeight: 3024).isUntouched)

            // The crop screen's warning and the print screen's warning are the
            // same arithmetic on `BookSpec`, so they cannot disagree about the
            // same square — which is what "a sentence with a number in it has to
            // compute the number" means one screen earlier than usual.
            let spec = BookSpec()
            check("a full-height crop of a phone photograph prints clean",
                  !wide.isSoft(on: spec), "\(spec.printedDPI(forSquare: wide.pixelSide()))")
            let tight = PhotoCrop(sourceWidth: 4032, sourceHeight: 3024,
                                  zoom: PhotoCrop.maxZoom).clamped()
            check("and cropped to the ceiling it prints soft",
                  tight.isSoft(on: spec), "\(spec.printedDPI(forSquare: tight.pixelSide()))")
            check("the two ways of asking agree",
                  PhotoMeasurement(id: UUID(), dayNumber: 1, pixels: tight.pixelSide())
                      .isSoft(on: spec) == tight.isSoft(on: spec))
            check("and the scale is not assumed to be one",
                  PhotoCrop(sourceWidth: 620, sourceHeight: 620).pixelSide(scale: 4) == 2480,
                  "\(PhotoCrop(sourceWidth: 620, sourceHeight: 620).pixelSide(scale: 4))")
        }

        print("— the print check measures the edge the page stretches —")
        do {
            // The page is square and fills, so a photograph is cropped to its
            // *short* edge and that is what is scaled to 8.25 inches. Measuring
            // the long one said a 2475 x 1856 landscape was clean at 300 dpi
            // while it printed at about 225 — a warning that answered about an
            // axis the book throws away.
            let spec = BookSpec()
            check("the edge that is actually stretched is soft",
                  spec.isSoft(square: 1856), "\(spec.printedDPI(forSquare: 1856)) dpi")

            // Through the readiness the print screen actually reads. The
            // fixture's pages carry no photo ids — nothing here can write a
            // JPEG — so the measurements are handed in directly rather than
            // pulled off entries that have none.
            let landscape = PhotoMeasurement(id: UUID(), dayNumber: 22, pixels: 1856)
            let squared = PhotoMeasurement(id: UUID(), dayNumber: 22, pixels: 2475)
            let soft = PrintReadiness.measure(plan: store.bookPlan, photos: [landscape],
                                              entriesWithoutPhoto: 0)
            let clean = PrintReadiness.measure(plan: store.bookPlan, photos: [squared],
                                               entriesWithoutPhoto: 0)
            check("so readiness flags the page a long-edge measurement passed",
                  !soft.isClean && clean.isClean,
                  "soft \(soft.softPhotos), clean \(clean.softPhotos)")

            // And the store's own path still runs, with the closure it is given
            // being the only source of pixels.
            check("readiness asks the caller for every photograph it measures",
                  store.printReadiness { _ in nil }.missingPhotos > 0,
                  "\(store.printReadiness { _ in nil }.missingPhotos)")
        }

        print("— a stop they didn't go to —")
        section: do {
            func made(_ key: String) -> (TripStore, [Stamp])? {
                let phone = TripStore(storeKey: nil, ritual: SilentRitualScheduler(),
                                      library: TripLibrary(key: key))
                phone.cityList = { nil }
                phone.participant = .one
                phone.role = .one
                phone.features.letters = true
                phone.setDayCount(20)
                phone.setStart(Calendar.trip.date(byAdding: .day, value: -5, to: phone.now)!)
                guard let bangkok = phone.addLeg(country: "Thailand", currency: .thb, firstStop: "Bangkok", nights: 2),
                      let pai = phone.addSegment(title: "Pai", nights: 2, toLeg: phone.legs[0].id),
                      let hue = phone.addLeg(country: "Vietnam", currency: .vnd, firstStop: "Hue", nights: 8),
                      let hoiAn = phone.addSegment(title: "Hoi An", nights: 4, toLeg: phone.legs[1].id),
                      let a = phone.addWaypoint(code: "BKK", city: "Bangkok", arrivalNote: "", toSegment: bangkok.id),
                      let b = phone.addWaypoint(code: "PAI", city: "Pai", arrivalNote: "", toSegment: pai.id),
                      let c = phone.addWaypoint(code: "HUE", city: "Hue", arrivalNote: "", toSegment: hue.id),
                      let d = phone.addWaypoint(code: "HOI", city: "Hoi An", arrivalNote: "", toSegment: hoiAn.id)
                else { return nil }
                return (phone, [a, b, c, d])
            }
            func sealed(_ number: Int, _ condition: LetterCondition, secret: Bool = false) -> Letter {
                Letter(number: number, title: "No. \(number)", writtenOn: Date(), condition: condition,
                       hint: "", paragraphs: ["…"], signature: "", sealedAt: Date(), secretCondition: secret)
            }
            guard let (phone, stops) = made("dithoi.library.checks-skip"),
                  let (other, _) = made("dithoi.library.checks-skip-other") else {
                check("the trip was made", false)
                break section
            }
            let (bkk, pai, hue, hoi) = (stops[0], stops[1], stops[2], stops[3])
            phone.letters = [sealed(1, .stamp("PAI")), sealed(2, .place("Pai")), sealed(3, .stamp("HOI")),
                             sealed(4, .finalStamp)]
            phone.arrive(at: bkk)
            check("a stop whose days have gone reads as past", phone.skipVerb(pai) == "We didn't go", phone.skipVerb(pai))
            check("and one still to come doesn't", phone.skipVerb(hoi) == "We're not going", phone.skipVerb(hoi))
            check("an earned stamp can't be skipped", !phone.canSkip(phone.stamps.first { $0.id == bkk.id }!))
            check("the question names the letters it strands and where the trail goes",
                  phone.skipMessage(pai).contains("01, 02") && phone.skipMessage(pai).contains("moves on to Hue"),
                  phone.skipMessage(pai))
            check("and promises no last letter while stops remain", phone.lettersOpening(onSkipping: pai).isEmpty)

            check("skipping opens nothing", phone.skip(pai).isEmpty)
            check("the trail moves on", phone.nextStamp?.id == hue.id, phone.nextStamp?.code ?? "nil")
            check("the stamp is there, unearned", phone.skippedStamps.map(\.code) == ["PAI"] && phone.earnedStamps.count == 1)
            check("a letter sealed to it can't be written any more, and says why",
                  LetterCondition.stamp("PAI").deadReason(phone.letterMoment) == "they skipped it"
                  && LetterCondition.place("Pai").deadReason(phone.letterMoment) == "they skipped it")
            check("the next letter is not promised there",
                  phone.nextLetterLine == "The next one opens in Hoi An.", phone.nextLetterLine ?? "nil")
            check("the book can say so", phone.skippedLine == "You didn't go to Pai.", phone.skippedLine ?? "nil")
            check("a skipped stamp isn't an orphan to be placed", phone.orphanedWaypoints.isEmpty)

            check("it can go back", phone.canPutBack(pai) && phone.putBack(pai) && phone.nextStamp?.id == pai.id)
            phone.skip(pai)
            phone.arrive(at: hue)
            check("a skipped stamp keeps its place among the earned ones",
                  { phone.reflowWaypoints(); return phone.orderedStamps.map(\.code) }() == ["BKK", "PAI", "HUE", "HOI"],
                  "\(phone.orderedStamps.map(\.code))")

            // The last letter: skipped stops don't count, and skipping the last
            // one left opens it, which the question says first.
            check("arriving at the last stop left promises the last letter",
                  phone.lettersOpening(onArrivalAt: hoi).map(\.number) == [3, 4],
                  "\(phone.lettersOpening(onArrivalAt: hoi).map(\.number))")
            check("so does skipping it", phone.lettersOpening(onSkipping: hoi).map(\.number) == [4])
            check("and the question says so", phone.skipMessage(hoi).contains("opens now"), phone.skipMessage(hoi))
            check("removing it is still refused", phone.removalRefusal(ofWaypoint: hoi) != nil)
            check("skipping it opens the last letter", phone.skip(hoi).map(\.number) == [4])
            check("and the trail is finished", phone.trailIsComplete && phone.nextStamp == nil)
            check("so neither can go back under a letter that's been read", !phone.canPutBack(hoi) && !phone.putBack(pai))
            let late = phone.arrive(at: pai)
            check("but going after all still counts, and opens what was sealed there",
                  late.map(\.number) == [1, 2] && phone.skippedStamps.map(\.code) == ["HOI"],
                  "\(late.map(\.number))")

            // Nothing earned is not a finished trail.
            other.letters = [sealed(1, .finalStamp)]
            for stamp in other.orderedStamps { other.skip(stamp) }
            check("a trail skipped whole has no last stamp",
                  !other.trailIsComplete && other.letters.allSatisfy { !$0.isOpen })
            check("and the book counts them", other.skippedLine == "Four stops you didn't go to.", other.skippedLine ?? "nil")
            other.putBack(other.orderedStamps[0])
            other.participant = .writer
            check("nobody at home can skip a stop", !other.canSkip(other.orderedStamps.first(where: \.isAhead)!)
                  && other.skip(other.orderedStamps.first(where: \.isAhead)!).isEmpty)

            // A place letter also opens on the itinerary's say-so. Not in a
            // stop they skipped, on the days the plan still puts them there.
            if let (planned, places) = made("dithoi.library.checks-skip-planned") {
                planned.arrive(at: places[0])
                planned.skip(places[1])
                planned.letters = [sealed(1, .place("Hue"))]
                check("the plan has them in Hue today", planned.currentCity == "Hue", planned.currentCity)
                planned.skip(places[2])
                check("a letter to a skipped city stays shut there", planned.openDueLetters().isEmpty)
                planned.letters = [sealed(1, .day(planned.dayNumber))]
                check("a day letter opened on those days doesn't say it was there",
                      planned.openDueLetters().count == 1 && planned.letters[0].openedPlace == nil,
                      planned.letters[0].openedPlace ?? "nil")
                planned.letters = [sealed(1, .finalStamp)]
                planned.skip(places[3])
                check("nor does the last letter say it opened back at the last stamp",
                      planned.letters[0].isOpen && planned.letters[0].openedPlace == nil,
                      planned.letters[0].openedPlace ?? "nil")
                Storage.forget("dithoi.library.checks-skip-planned")
            }

            // Two phones, one round: an arrival outranks a later skip, or any
            // later copy that never heard of it, whichever phone merges.
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            var arrived = Stamp(code: "HUE", city: "Hue", index: 3, earnedOn: t0, arrivalNote: "", updatedAt: t0)
            arrived.latitude = 16.46
            var skipped = arrived
            skipped.earnedOn = nil
            skipped.skippedOn = t0.addingTimeInterval(300)
            skipped.updatedAt = t0.addingTimeInterval(300)
            var renumbered = skipped
            renumbered.skippedOn = nil
            renumbered.index = 4
            for (name, later) in [("skip", skipped), ("renumbering", renumbered)] {
                let one = [arrived].mergedKeepingArrivals(with: [later]), two = [later].mergedKeepingArrivals(with: [arrived])
                check("a later \(name) doesn't take an arrival back, on either phone",
                      one == two && one.first?.earnedOn == t0 && one.first?.skipped == false && one.first?.latitude == 16.46)
            }
            var gone = skipped
            gone.deletedAt = gone.updatedAt
            check("a removal still wins", [arrived].mergedKeepingArrivals(with: [gone]).first?.isDeleted == true)

            check("moving the dates moves the skip with them",
                  TripShift.stamps([skipped], by: 2).first?.skippedOn == TripShift.move(skipped.skippedOn!, by: 2))
            var old = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(skipped))) as? [String: Any] ?? [:]
            old["skippedOn"] = nil
            let read = (try? JSONSerialization.data(withJSONObject: old)).flatMap { try? JSONDecoder().decode(Stamp.self, from: $0) }
            check("a stamp saved before skipping existed still opens", read?.isAhead == true)
            Storage.forget("dithoi.library.checks-skip")
            Storage.forget("dithoi.library.checks-skip-other")
        }

        print("— a stop placed by hand —")
        section: do {
            let fixture = CityPositions(tsv: """
            #\tTH\tThailand
            #\tMM\tMyanmar
            TH\t13.754\t100.501\t5104476\tBangkok
            TH\t18.790\t98.985\t127240\tChiang Mai\tChiangmai
            TH\t19.919\t99.215\t24000\tFang
            MM\t20.450\t99.880\t51553\tTachilek
            """)
            var placedClock = Date()
            let phone = TripStore(storeKey: nil, clock: { placedClock }, ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-placed"))
            phone.cityList = { fixture }
            phone.setDayCount(20)
            guard let first = phone.addLeg(country: "Thailand", currency: .thb, firstStop: "Chiang Mai", nights: 3),
                  let village = phone.addSegment(title: "Tha Ton", nights: 2, toLeg: phone.legs[0].id) else {
                check("the trip was made", false)
                break section
            }
            _ = first
            let spot = CityPositions.Position(latitude: 20.06, longitude: 99.36)
            check("the nearest town says where it is",
                  phone.nearestTownLine(to: spot, inCountry: "Thailand") == "22 km north-east of Fang.",
                  phone.nearestTownLine(to: spot, inCountry: "Thailand") ?? "nil")
            check("standing on a town says so",
                  phone.nearestTownLine(to: .init(latitude: 19.92, longitude: 99.216), inCountry: "Thailand") == "In Fang, or as good as.")
            check("an unknown country names no town", phone.nearestTownLine(to: spot, inCountry: "Atlantis") == nil)
            check("the map opens on the stop beside it",
                  phone.placingStart(inCountry: "Thailand", segmentID: village.id)?.position.latitude == 18.79
                  && phone.placingStart(inCountry: "Thailand", segmentID: nil)?.isNearby == true)
            check("or the biggest city of a country with nothing in it yet",
                  phone.placingStart(inCountry: "Myanmar", segmentID: nil).map { $0.position.latitude == 20.45 && !$0.isNearby } == true)
            check("or nowhere, never a guess", phone.placingStart(inCountry: "Atlantis", segmentID: nil) == nil)

            guard let tha = phone.addWaypoint(code: "THA", city: "Tha Ton", arrivalNote: "", toSegment: village.id) else {
                check("the stamp was made", false)
                break section
            }
            check("a village the list doesn't know starts with none", !tha.hasLocation)
            let before = phone.stamps.first { $0.id == tha.id }?.updatedAt ?? .distantFuture
            placedClock.addTimeInterval(60)
            check("and takes the one somebody gives it",
                  phone.updateWaypoint(tha.id, placedAt: spot) && phone.stamps.first { $0.id == tha.id }?.latitude == 20.06)
            check("as an edit, so the other phone gets it",
                  phone.stamps.first { $0.id == tha.id }.map { $0.updatedAt > before } == true)
            check("so the distance to it answers before anybody arrives",
                  phone.kilometresToNextStop(fromLatitude: 19.919, longitude: 99.215) == 22,
                  "\(phone.kilometresToNextStop(fromLatitude: 19.919, longitude: 99.215) ?? -1)")
            phone.backfillWaypointPositions()
            check("the backfill leaves it alone", phone.stamps.first { $0.id == tha.id }?.latitude == 20.06)
            check("moving the stamp to another city drops it",
                  phone.updateWaypoint(tha.id, city: "Chiang Mai") && phone.stamps.first { $0.id == tha.id }?.latitude == 18.79)
            check("a new stamp can be placed as it is made",
                  phone.addWaypoint(code: "CMP", city: "The camp", arrivalNote: "", toSegment: village.id, placedAt: spot)?.longitude == 99.36)
            Storage.forget("dithoi.library.checks-placed")
        }

        print("— arriving opens the letters written from home —")
        section: do {
            // Only the packed trip sets `unlocksLetter`. Everything sealed at
            // home is keyed to a code, a place or the last stamp, and arriving
            // used to leave all of those for the next wake to open unseen.
            let fixture = CityPositions(tsv: """
            #\tTH\tThailand
            #\tVN\tVietnam
            TH\t13.754\t100.501\t5104476\tBangkok
            TH\t18.790\t98.985\t127240\tChiang Mai
            VN\t15.879\t108.335\t32757\tHoi An
            """)
            let phone = TripStore(storeKey: nil, ritual: SilentRitualScheduler(),
                                  library: TripLibrary(key: "dithoi.library.checks-arrival-letters"))
            phone.cityList = { fixture }
            phone.participant = .one
            phone.role = .one
            phone.features.letters = true
            check("a trip with no stops has nowhere to frame", phone.itineraryPositions.isEmpty)
            phone.setDayCount(20)
            guard let bangkok = phone.addLeg(country: "Thailand", currency: .thb, firstStop: "Bangkok", nights: 4),
                  let chiangMai = phone.addSegment(title: "Chiang Mai", nights: 5, toLeg: phone.legs[0].id),
                  let camp = phone.addSegment(title: "Doi Inthanon camp", nights: 1, toLeg: phone.legs[0].id),
                  let hoiAn = phone.addLeg(country: "Vietnam", currency: .vnd, firstStop: "Hoi An", nights: 4),
                  let bkk = phone.addWaypoint(code: "BKK", city: "Bangkok", arrivalNote: "", toSegment: bangkok.id),
                  let cnx = phone.addWaypoint(code: "CNX", city: "Chiang Mai", arrivalNote: "", toSegment: chiangMai.id),
                  let hoi = phone.addWaypoint(code: "HOI", city: "Hoi An", arrivalNote: "", toSegment: hoiAn.id)
            else {
                check("the trip was made", false)
                break section
            }
            _ = camp
            check("the map frames the plan, in order, skipping what the list doesn't know",
                  phone.itineraryPositions.map(\.latitude) == [13.754, 18.79, 15.879],
                  "\(phone.itineraryPositions.map(\.latitude))")

            func sealed(_ number: Int, _ condition: LetterCondition, secret: Bool = false) -> Letter {
                Letter(number: number, title: "No. \(number)", writtenOn: phone.now, condition: condition,
                       hint: "", paragraphs: ["…"], signature: "", sealedAt: phone.now,
                       secretCondition: secret)
            }
            phone.letters = [sealed(1, .stamp("CNX")), sealed(2, .place("Hoi An")), sealed(3, .finalStamp),
                             sealed(4, .stamp("HOI"), secret: true), sealed(5, .hidden), sealed(6, .day(18))]

            check("a stamp with nothing sealed to it promises nothing",
                  phone.lettersOpening(onArrivalAt: bkk).isEmpty)
            check("the next letter is named by where it opens",
                  phone.nextLetterLine == "The next one opens in Chiang Mai.", phone.nextLetterLine ?? "nil")
            check("and arriving there opens nothing else",
                  phone.arrive(at: bkk).isEmpty && phone.letters.allSatisfy { !$0.isOpen })

            check("the trail promises the letter keyed to the code",
                  phone.lettersOpening(onArrivalAt: cnx).map(\.number) == [1],
                  "\(phone.lettersOpening(onArrivalAt: cnx).map(\.number))")
            let atChiangMai = phone.arrive(at: cnx)
            check("and arriving opens it, on the tap, for the stamp screen",
                  atChiangMai.map(\.number) == [1], "\(atChiangMai.map(\.number))")
            check("recording the place that opened it",
                  phone.letters.first { $0.number == 1 }?.openedPlace == "Chiang Mai")
            check("so the next wake has nothing left to open", phone.openDueLetters().isEmpty)
            check("the next letter moves on to the next place",
                  phone.nextLetterLine == "The next one opens in Hoi An.", phone.nextLetterLine ?? "nil")

            check("the last stamp promises its place and the final letter, never the secret one",
                  phone.lettersOpening(onArrivalAt: hoi).map(\.number) == [2, 3],
                  "\(phone.lettersOpening(onArrivalAt: hoi).map(\.number))")
            let atHoiAn = phone.arrive(at: hoi)
            check("arriving opens all three, the secret one included",
                  atHoiAn.map(\.number) == [2, 3, 4], "\(atHoiAn.map(\.number))")
            check("and a hidden condition still never fires",
                  phone.letters.first { $0.number == 5 }?.isOpen == false)
            check("which leaves the day letter as the next one, never the hidden one",
                  phone.nextLetterLine == "The next one opens on day 18."
                  || (phone.dayNumber == 17 && phone.nextLetterLine == "The next one opens tomorrow."),
                  phone.nextLetterLine ?? "nil")

            // A withheld condition is never the next one, even when it is the
            // only one left.
            phone.letters = [sealed(7, .stamp("CNX"), secret: true)]
            check("a secret letter is never named as the next", phone.nextLetterLine == nil,
                  phone.nextLetterLine ?? "nil")
        }

        print("— the keypad types money, not whole numbers —")
        do {
            // There was no point key, so €3.50 could not be entered at all,
            // and `isEditable` refused any line with cents in it.
            var euros = AmountEntry(currency: .eur)
            check("a currency with cents gets a point", euros.keys.contains(.point) && !euros.keys.contains(.thousands))
            for key: AmountEntry.Key in [.digit(3), .point, .digit(5), .digit(0)] { euros.press(key) }
            check("3 . 5 0 is €3.50", euros.text == "3.50" && near(euros.amount, 3.5), euros.text)
            check("and shows its trailing zero", euros.display == "3.50", euros.display)
            euros.press(.digit(1))
            check("a third place is refused", euros.text == "3.50", euros.text)
            euros.press(.point)
            check("and so is a second point", euros.text == "3.50", euros.text)
            euros.switchCurrency(to: .thb)
            check("into baht the cents go, visibly", euros.text == "3" && euros.currency == .thb, euros.text)

            var baht = AmountEntry(currency: .thb)
            check("a currency without cents keeps 000", baht.keys.contains(.thousands) && !baht.keys.contains(.point))
            baht.press(.point)
            check("and a point does nothing there", baht.text.isEmpty, baht.text)
            baht.press(.digit(0))
            baht.press(.thousands)
            check("no leading zeros", baht.text.isEmpty, baht.text)
            for key: AmountEntry.Key in [.digit(4), .digit(5), .thousands] { baht.press(key) }
            check("4 5 000 is ฿45,000", baht.text == "45000" && baht.display == "45,000", baht.display)
            for _ in 0..<20 { baht.press(.digit(9)) }
            check("and it stops at twelve characters", baht.text.count == AmountEntry.maxLength, "\(baht.text.count)")

            var started = AmountEntry(currency: .eur)
            started.press(.point)
            check("a point on nothing is 0.", started.text == "0." && started.display == "0.", started.text)

            check("a whole amount reopens without a .00",
                  AmountEntry(amount: 12, currency: .eur).text == "12")
            check("cents reopen as typed", AmountEntry(amount: 3.5, currency: .eur).text == "3.50")
            check("and grouping is the display's, not the text's",
                  AmountEntry(amount: 1_250.5, currency: .eur).display == "1,250.50")

            let line = Expense(date: store.now, amount: 3.5, currency: .eur, payer: .one,
                               split: .evenly, note: "Coffee", country: "Thailand")
            check("€3.50 can be edited", line.isEditable)
            var bahtCents = line
            bahtCents.currency = .thb
            check("฿3.50 can't — the keypad has no point for baht", !bahtCents.isEditable)
            var tooFine = line
            tooFine.amount = 3.505
            check("nor can a third decimal place", !tooFine.isEditable)
        }

        print("— the whole ledger, not the newest six —")
        do {
            let fixture = CheckTrip.snapshot()
            let ledgerStore = TripStore(storeKey: nil, snapshot: fixture,
                                        clock: { Calendar.trip.date(byAdding: DateComponents(day: 11, hour: 20),
                                                                    to: fixture.start)! },
                                        ritual: SilentRitualScheduler())
            let all = ledgerStore.ledger
            check("every live line is reachable", all.count == ledgerStore.expenses.live.count && all.count > 6,
                  "\(all.count)")
            check("newest first", all.first?.note == "Dry bags and a poncho", all.first?.note ?? "nil")
            let days = ledgerStore.ledgerDays
            check("grouped by day, today first", days.first?.day == 12 && days.last?.day == 1,
                  "\(days.first?.day ?? -1)…\(days.last?.day ?? -1)")
            check("a day's heading names its date", ledgerStore.ledgerHeading(forDay: 12).hasPrefix("Day 12 · "),
                  ledgerStore.ledgerHeading(forDay: 12))
            check("and its total is that day's spending", ledgerStore.ledgerTotal(forDay: 12) == "฿1,240",
                  ledgerStore.ledgerTotal(forDay: 12) ?? "nil")
            ledgerStore.delete(all[0].id)
            check("a deleted line leaves the ledger", !ledgerStore.ledger.contains { $0.id == all[0].id })

            print("— filing a line under another day —")
            check("today, every earlier day, and before we left",
                  ledgerStore.expenseDays == Array((0...12).reversed()), "\(ledgerStore.expenseDays)")
            check("today is now", ledgerStore.expenseDate(forDay: 12) == ledgerStore.now)
            let lastNight = ledgerStore.expenseDate(forDay: 11)
            check("yesterday is yesterday at this time of day",
                  ledgerStore.dayNumber(for: lastNight) == 11
                    && Calendar.trip.component(.hour, from: lastNight)
                        == Calendar.trip.component(.hour, from: ledgerStore.now),
                  "\(Calendar.trip.component(.hour, from: lastNight)) vs \(Calendar.trip.component(.hour, from: ledgerStore.now))")
            check("the chips say it in words",
                  ledgerStore.expenseDayLabel(12) == "Today" && ledgerStore.expenseDayLabel(11) == "Yesterday"
                    && ledgerStore.expenseDayLabel(0) == "Before we left"
                    && ledgerStore.expenseDayLabel(5).hasPrefix("Day 5 · "),
                  ledgerStore.expenseDayLabel(5))
            let vietnamDay = ledgerStore.legs[1].startDay
            check("a backdated line is stamped with where they were that day",
                  ledgerStore.expenseCountry(forDay: vietnamDay) == ledgerStore.legs[1].country
                    && ledgerStore.expenseCountry(forDay: 3) == "Thailand",
                  ledgerStore.expenseCountry(forDay: vietnamDay))
            check("and one from before they left with nowhere", ledgerStore.expenseCountry(forDay: 0) == "")

            let thaiBefore = ledgerStore.spent(inCountry: "Thailand")?.local ?? 0
            let spentBefore = ledgerStore.spentHome
            ledgerStore.add(Expense(date: ledgerStore.expenseDate(forDay: 0), amount: 400, currency: .eur,
                                    payer: .one, split: .evenly, note: "Flights",
                                    country: ledgerStore.expenseCountry(forDay: 0)))
            check("a deposit before day 1 counts towards the trip",
                  near(ledgerStore.spentHome, spentBefore + 400, 0.01))
            check("but towards no country", near(ledgerStore.spent(inCountry: "Thailand")?.local ?? 0, thaiBefore, 0.5))
            check("and files under its own day", ledgerStore.ledgerDays.last?.day == 0
                    && ledgerStore.ledgerHeading(forDay: 0).hasPrefix("Before day 1 · "),
                  ledgerStore.ledgerHeading(forDay: 0))

            let early = TripStore(storeKey: nil, snapshot: fixture,
                                  clock: { Calendar.trip.date(byAdding: .day, value: -5, to: fixture.start)! },
                                  ritual: SilentRitualScheduler())
            check("before departure, today is the only answer", early.expenseDays == [early.trueDayNumber],
                  "\(early.expenseDays)")
        }

        print("— a trip with no budget —")
        do {
            var fixture = CheckTrip.snapshot()
            fixture.budget = 0
            let free = TripStore(storeKey: nil, snapshot: fixture,
                                 clock: { Calendar.trip.date(byAdding: .day, value: 11, to: fixture.start)! },
                                 ritual: SilentRitualScheduler())
            check("no budget is not \"of €0\"", free.moneyHeadline == "\(free.homeTextRounded(free.spentHome)) spent",
                  free.moneyHeadline)
            check("nor \"on the burn\"", !free.burnLine.contains("burn") && free.burnLine.hasSuffix("a day so far."),
                  free.burnLine)
            check("and \"is this cheap?\" has nothing to say", free.budgetComparison(forHome: 25) == nil)
            check("Money offers to set one", free.offersBudgetNudge)
            for _ in 0..<3 { free.noteBudgetNudgeShown() }
            check("three times, and then lets it go", !free.offersBudgetNudge && free.budgetNudgeShows == 3)
            free.noteBudgetNudgeShown()
            check("and stops counting", free.budgetNudgeShows == 3)
            let reopened = TripStore(storeKey: nil, snapshot: free.snapshot, ritual: SilentRitualScheduler())
            check("which survives a relaunch", reopened.budgetNudgeShows == 3 && !reopened.offersBudgetNudge)

            free.expenses.removeAll()
            check("nothing spent says so", free.burnLine.hasSuffix("nothing spent yet."), free.burnLine)

            free.budget = 8_000
            check("with a budget the headline is \"of\"", free.moneyHeadline.contains(" of "), free.moneyHeadline)
            check("the verdict comes back", free.burnLine.contains("burn"), free.burnLine)
            check("and so does the comparison", free.budgetComparison(forHome: 25) != nil)

            var watching = CheckTrip.snapshot()
            watching.budget = 0
            watching.participant = .writer
            let home = TripStore(storeKey: nil, snapshot: watching, ritual: SilentRitualScheduler())
            check("the observer is never asked for a budget", !home.offersBudgetNudge)
        }

        print("— by country counts the card payments —")
        do {
            let fixture = CheckTrip.snapshot()
            let carded = TripStore(storeKey: nil, snapshot: fixture,
                                   clock: { Calendar.trip.date(byAdding: .day, value: 11, to: fixture.start)! },
                                   ritual: SilentRitualScheduler())
            check("a baht-only country is exact", carded.spentText(inCountry: "Thailand") == "฿62,400"
                    && carded.conversionNote(inCountry: "Thailand") == nil,
                  carded.spentText(inCountry: "Thailand") ?? "nil")
            carded.add(Expense(date: carded.now, amount: 52, currency: .eur, payer: .one, split: .evenly,
                               note: "Elephant sanctuary", country: "Thailand"))
            let withCard = carded.spent(inCountry: "Thailand")
            let expected = 62_400 + carded.rates.snapshot.convert(52, from: .eur, to: .thb)
            check("a euro card payment in Thailand counts in Thailand",
                  near(withCard?.local ?? 0, expected, 0.5) && withCard?.converted == true,
                  "\(withCard?.local ?? -1) vs \(expected)")
            check("and the figure says it was converted",
                  carded.spentText(inCountry: "Thailand")?.hasPrefix("≈฿") == true,
                  carded.spentText(inCountry: "Thailand") ?? "nil")
            check("and why", carded.conversionNote(inCountry: "Thailand") == "≈ because €52.00 of it was paid in another currency.",
                  carded.conversionNote(inCountry: "Thailand") ?? "nil")

            print("— settle up counts its currencies —")
            let plain = TripStore(storeKey: nil, snapshot: fixture, ritual: SilentRitualScheduler())
            check("all in baht", plain.settleCurrencyLine == "All in one currency, so nothing to convert.",
                  plain.settleCurrencyLine)
            check("and the euro card payment joins the rows", carded.settleCurrencies.contains(.eur)
                    && carded.settleCurrencyLine == "Across two currencies, netted down to one number.",
                  carded.settleCurrencyLine)
            plain.expenses.removeAll()
            check("nothing shared says so", plain.settleCurrencyLine == "Nothing shared yet.",
                  plain.settleCurrencyLine)
        }

        print("— settling with both of you at one phone —")
        do {
            let fixture = CheckTrip.snapshot()
            let alone = TripStore(storeKey: nil, snapshot: fixture, ritual: SilentRitualScheduler())
            check("this build can't invite, so one phone may settle", !alone.sync.canInvite && alone.settlesOnOnePhone)
            let owed = alone.balanceAmountHome
            let debtor = alone.debtor
            let spend = alone.spentHome
            check("there is something to settle", owed > 1)
            let settled = alone.settleTogether(note: "Settled in cash", in: .thb)
            check("it clears at once", settled?.isConfirmed == true && near(alone.netBalanceHome, 0),
                  "left \(alone.netBalanceHome)")
            check("agreed by the one who was asked, in person",
                  settled?.confirmedBy == settled?.awaiting && settled?.confirmedInPerson == true)
            check("and the debtor is the one who paid", alone.ledger.first { $0.kind == .transfer }?.payer.traveller == debtor)
            check("it moves the balance, never the burn", near(alone.spentHome, spend))

            let waiting = TripStore(storeKey: nil, snapshot: fixture, ritual: SilentRitualScheduler())
            let proposal = waiting.proposeSettlement(note: "Written off")!
            waiting.confirmSettlement(proposal.id, inPerson: true)
            check("a pending proposal can be agreed in person too",
                  waiting.pendingSettlement == nil && near(waiting.netBalanceHome, 0)
                    && waiting.settlements.first?.confirmedBy == proposal.awaiting)

            var watching = fixture
            watching.participant = .writer
            let home = TripStore(storeKey: nil, snapshot: watching, ritual: SilentRitualScheduler())
            check("the observer settles nothing", !home.settlesOnOnePhone && home.settleTogether(note: "x") == nil)

            // A proposal written before the field existed still decodes.
            if let encoded = try? JSONEncoder().encode(proposal),
               var json = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] {
                json.removeValue(forKey: "confirmedInPerson")
                let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
                let decoded = try? JSONDecoder().decode(SettlementProposal.self, from: data)
                check("an older proposal opens without the in-person flag",
                      decoded != nil && decoded?.confirmedInPerson == nil)
            } else {
                check("an older proposal opens without the in-person flag", false, "couldn't encode")
            }
        }

        print("— the ledger as a spreadsheet —")
        do {
            check("a formula is defused", LedgerExport.field("=HYPERLINK(\"x\")") == "\"'=HYPERLINK(\"\"x\"\")\"",
                  LedgerExport.field("=HYPERLINK(\"x\")"))
            check("so is a leading minus or at", LedgerExport.field("-5") == "'-5" && LedgerExport.field("@me") == "'@me")
            check("a comma is quoted", LedgerExport.field("Dinner, old town") == "\"Dinner, old town\"")
            check("a plain field is left alone", LedgerExport.field("Khao soi") == "Khao soi")

            let fixture = CheckTrip.snapshot()
            let exporting = TripStore(storeKey: nil, snapshot: fixture, ritual: SilentRitualScheduler())
            let gone = exporting.ledger[0]
            exporting.delete(gone.id)
            let rows = exporting.ledgerCSV.components(separatedBy: "\r\n").filter { !$0.isEmpty }
            check("one row a live line, and a header", rows.count == exporting.expenses.live.count + 1,
                  "\(rows.count) rows")
            check("oldest first", rows.dropFirst().first?.contains("\"Guesthouse, Bangkok\"") == true,
                  rows.dropFirst().first ?? "nil")
            check("a deleted line isn't in it", !rows.contains { $0.contains(gone.note) })
            check("named for the trip", exporting.ledgerFileName == "Ledger — \(CheckTrip.defaultTripName).csv",
                  exporting.ledgerFileName)
            exporting.tripName = "Laos / Thai: '26"
            check("with nothing a file system objects to", exporting.ledgerFileName == "Ledger — Laos  Thai '26.csv",
                  exporting.ledgerFileName)
            exporting.tripName = ""
            check("and plainly when nobody named it", exporting.ledgerFileName == "Ledger.csv")

            let stray = Storage.exportDirectory.appendingPathComponent("stray.pdf")
            try? Data("x".utf8).write(to: stray)
            let written = exporting.writeLedgerCSV()
            let names = (try? FileManager.default.contentsOfDirectory(atPath: Storage.exportDirectory.path)) ?? []
            check("it goes to the export folder, alone", written != nil && names == ["Ledger.csv"], "\(names)")
            check("and is what was built",
                  written.flatMap { try? String(contentsOf: $0, encoding: .utf8) } == exporting.ledgerCSV)
            Storage.clearExports()
        }

        print("— a line keeps the rate it was written down at —")
        do {
            func rates(baht: Double, day: TimeInterval) -> RateSnapshot {
                var table = RateSnapshot.builtIn.perEuro
                table["THB"] = baht
                return RateSnapshot(perEuro: table, updatedAt: Date(timeIntervalSince1970: day * 86_400), source: .live)
            }
            func trip(_ clear: Bool = true) -> TripStore {
                var snapshot = CheckTrip.snapshot()
                if clear { snapshot.expenses = [] }
                return TripStore(storeKey: nil, snapshot: snapshot, ritual: SilentRitualScheduler())
            }
            func dinner(_ store: TripStore, _ amount: Double = 1_000, _ currency: Currency = .thb) -> Expense {
                Expense(date: store.now, amount: amount, currency: currency, payer: .one,
                        split: .evenly, note: "Dinner", country: "Thailand")
            }

            let kept = trip()
            kept.rates.applyForTesting(rates(baht: 40, day: 20_000))
            kept.add(dinner(kept))
            check("฿1,000 at 40 is €25", near(kept.spentHome, 25), "\(kept.spentHome)")
            kept.rates.applyForTesting(rates(baht: 50, day: 20_010))
            check("and still €25 when the baht has moved", near(kept.spentHome, 25), "\(kept.spentHome)")
            check("while a new amount is priced at today's", near(kept.inHome(1_000, from: .thb), 20))
            kept.add(dinner(kept))
            check("and a new line at its own", near(kept.spentHome, 45), "\(kept.spentHome)")
            check("the balance too", near(kept.netBalanceHome, 22.5), "\(kept.netBalanceHome)")
            check("half of two ฿1,000 bills is ฿1,000, whatever either was worth",
                  near(kept.balance(in: .thb), 1_000), "\(kept.balance(in: .thb))")
            check("the words under it stop claiming today's rates",
                  kept.rateNote(for: kept.spending, into: [.eur]) == "at each line's own rate"
                      && kept.settleRatePrefix.hasPrefix("each line at its own rate"),
                  kept.rateNote(for: kept.spending, into: [.eur]) + " / " + kept.settleRatePrefix)
            check("and a day in one currency keeps the rates' age",
                  kept.rateNote(for: kept.spending, into: [.thb]) == kept.rates.disclaimer)

            // By country goes the other way, home money into baht.
            let card = trip()
            card.rates.applyForTesting(rates(baht: 40, day: 20_000))
            card.add(dinner(card, 10, .eur))
            card.rates.applyForTesting(rates(baht: 50, day: 20_010))
            check("a card payment keeps its baht in the country's total",
                  near(card.spent(inCountry: "Thailand")?.local ?? 0, 400),
                  "\(card.spent(inCountry: "Thailand")?.local ?? -1)")
            check("and in the day's", card.ledgerTotal(forDay: card.dayNumber(for: card.now)) == "≈฿400"
                      && card.dayFacts(forDay: card.dayNumber(for: card.now)).spent == 400,
                  card.ledgerTotal(forDay: card.dayNumber(for: card.now)) ?? "nil")

            // An edit is not a new purchase.
            var typo = kept.expenses[0]
            typo.amount = 2_000
            typo.rate = nil      // what the sheet hands over
            check("the sheet prices an edit at the line's rate",
                  near(kept.inHome(2_000, from: .thb, editing: kept.expenses[0]), 50))
            kept.update(typo)
            check("and saving agrees with it", near(kept.inHome(kept.expenses[0]), 50), "\(kept.inHome(kept.expenses[0]))")
            typo.currency = .sgd
            typo.amount = 14.9
            kept.update(typo)
            check("a currency its rate never knew takes a new one",
                  kept.expenses[0].rate?.knows(.sgd) == true && near(kept.inHome(kept.expenses[0]), 10),
                  "\(kept.inHome(kept.expenses[0]))")

            let nights = trip()
            nights.rates.applyForTesting(rates(baht: 40, day: 20_000))
            nights.addRepeating(dinner(nights), nights: 3)
            check("every night of a stay has one", nights.expenses.count == 3
                      && nights.expenses.allSatisfy { $0.rate?.knows(.thb) == true })

            // Nothing true to write down yet.
            let early = trip()
            early.add(dinner(early))
            check("the shipped rates are never written on a line", early.expenses[0].rate == nil)
            let written = early.expenses[0].updatedAt
            early.rates.applyForTesting(rates(baht: 40, day: 20_000))
            check("the first live ones are", near(early.spentHome, 25)
                      && early.expenses[0].rate?.asOf == Date(timeIntervalSince1970: 20_000 * 86_400))
            check("without counting as an edit", early.expenses[0].updatedAt == written)
            early.rates.applyForTesting(rates(baht: 50, day: 20_010))
            check("and only the first", near(early.spentHome, 25), "\(early.spentHome)")

            // Home changed since: the part the line never recorded is today's.
            early.homeCurrency = .jpy
            check("a home currency the line never knew converts from its euros",
                  near(early.spentHome, 25 * RateSnapshot.builtIn.perEuro(.jpy), 0.5), "\(early.spentHome)")

            // Settling, with the rate moving under it.
            let settling = trip()
            settling.rates.applyForTesting(rates(baht: 40, day: 20_000))
            settling.add(dinner(settling))
            settling.add(dinner(settling, 30, .eur))
            settling.rates.applyForTesting(rates(baht: 50, day: 20_010))
            settling.settleTogether(note: "Settled in cash", in: .thb)
            check("a tab with two currencies in it settles to nothing", near(settling.netBalanceHome, 0),
                  "\(settling.netBalanceHome)")
            settling.rates.applyForTesting(rates(baht: 30, day: 20_020))
            check("and stays settled when the baht moves", near(settling.netBalanceHome, 0),
                  "\(settling.netBalanceHome)")

            // Asked at 40, agreed at 50. The transfer is worth what they agreed.
            let slow = trip()
            slow.rates.applyForTesting(rates(baht: 40, day: 20_000))
            slow.add(dinner(slow, 60, .eur))
            let asked = slow.proposeSettlement(note: "Settled in cash", in: .thb)!
            slow.rates.applyForTesting(rates(baht: 50, day: 20_010))
            slow.confirmSettlement(asked.id, inPerson: true)
            check("the baht moving between asking and agreeing leaves nothing owed",
                  near(slow.netBalanceHome, 0) && near(asked.amountPaid, 1_200), "\(slow.netBalanceHome)")

            print("— and the merge doesn't lose it —")
            let older = LineRate(perEuro: ["EUR": 1, "THB": 40], asOf: Date(timeIntervalSince1970: 1_000))
            let newer = LineRate(perEuro: ["EUR": 1, "THB": 50], asOf: Date(timeIntervalSince1970: 2_000))
            var mine = dinner(kept)
            var theirs = mine
            (mine.rate, theirs.rate) = (newer, older)
            check("two phones that filled one line differently agree, on the earlier",
                  [mine].mergedKeepingRates(with: [theirs]).first?.rate == older
                      && [theirs].mergedKeepingRates(with: [mine]).first?.rate == older)
            theirs.rate = nil
            theirs.note = "Dinner by the river"
            theirs.updatedAt = mine.updatedAt.addingTimeInterval(60)
            let edited = [mine].mergedKeepingRates(with: [theirs]).first
            check("an edit from a phone with no rate wins, and keeps the rate",
                  edited?.note == "Dinner by the river" && edited?.rate == newer)
            // Through the sync itself, not only the rule.
            let here = trip(), there = TripStore(storeKey: nil, snapshot: here.snapshot, ritual: SilentRitualScheduler())
            here.expenses = [mine]
            there.expenses = [theirs]
            check("and a sync round is what does it",
                  SyncMerge.merge(local: there.payload, remote: here.payload, as: .two).payload.expenses.first?.rate == newer)
            theirs.currency = .sgd
            check("but not one for another currency",
                  [mine].mergedKeepingRates(with: [theirs]).first?.rate == nil)

            print("— and an old or broken ledger still opens —")
            mine.rate = newer
            if let data = try? JSONEncoder().encode(mine),
               var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                func reopened(_ json: [String: Any]) -> Expense? {
                    (try? JSONSerialization.data(withJSONObject: json))
                        .flatMap { try? JSONDecoder().decode(Expense.self, from: $0) }
                }
                check("the rate survives being saved", reopened(json)?.rate == newer)
                json["rate"] = "forty"
                check("a rate that won't read costs only the rate",
                      reopened(json)?.amount == 1_000 && reopened(json)?.rate == nil)
                json.removeValue(forKey: "rate")
                check("and a line from before has none", reopened(json)?.amount == 1_000 && reopened(json)?.rate == nil)
            } else {
                check("the rate survives being saved", false, "couldn't encode")
            }

            print("— the spreadsheet has the rate and its day —")
            let sheet = trip()
            sheet.rates.applyForTesting(rates(baht: 40, day: 20_000))
            sheet.add(dinner(sheet))
            sheet.add(dinner(sheet, 30, .eur))
            sheet.rates.applyForTesting(rates(baht: 50, day: 20_010))
            let rows = sheet.ledgerCSV.components(separatedBy: "\r\n")
            let day = Date(timeIntervalSince1970: 20_000 * 86_400).text("yyyy-MM-dd")
            check("the headings name both", rows[0].contains(",EUR,Rate per 1 EUR,Rate from,"), rows[0])
            check("a baht line at its own", rows.contains { $0.contains(",1000,THB,25.00,40.0000,\(day),") },
                  rows.joined(separator: " | "))
            check("a euro line with neither", rows.contains { $0.contains(",30.00,EUR,30.00,,,") },
                  rows.joined(separator: " | "))
            let shipped = trip()
            shipped.add(dinner(shipped))
            check("and the shipped rates say so", shipped.ledgerCSV.contains(",built-in,"))
        }

        print("— the other phone is told a settlement is waiting —")
        do {
            let fixture = CheckTrip.snapshot()
            func phone(_ slot: Traveller, observer: Bool = false) -> TripStore {
                var snapshot = fixture
                if observer { snapshot.participant = .writer }
                let box = LoopbackSyncTransport(named: "checks-settling")
                box.latency = .zero
                let store = TripStore(storeKey: nil, snapshot: snapshot, sync: SyncCoordinator(transport: box),
                                      ritual: SilentRitualScheduler())
                store.role = slot
                return store
            }
            let clean = LoopbackSyncTransport(named: "checks-settling")
            clean.erase()
            let asking = phone(.one), asked = phone(.two), home = phone(.two, observer: true)
            func told(_ store: TripStore) -> [String] { store.sync.notices.map(\.text) }

            await asking.syncNow()
            await asked.syncNow()
            check("nothing waiting, nothing said", asked.settlementAsk == nil && asked.settlementStanding == nil
                      && told(asked).isEmpty, "\(told(asked))")

            let proposal = asking.proposeSettlement(note: "Settled in cash", in: .thb)!
            let money = Currency.thb.format(proposal.amountPaid)
            let name = asking.name(for: .one)
            await asking.syncNow()
            check("the one who asked isn't told", told(asking).isEmpty && asking.settlementAsk == nil
                      && asking.settlementStanding == "You asked to settle \(money). It's waiting on \(asking.name(for: .two)).",
                  asking.settlementStanding ?? "nil")
            await asked.syncNow()
            check("the other one is", told(asked) == ["\(name) wants to settle \(money). It clears when you agree, on Money."],
                  "\(told(asked))")
            check("and Today and Money go on saying so", asked.settlementAsk == "\(name) wants to settle \(money)"
                      && asked.settlementStanding == "\(name) asked to settle \(money). It's waiting on you.",
                  asked.settlementAsk ?? "nil")
            await asked.syncNow()
            check("the banner once", told(asked).count == 1, "\(told(asked))")
            await home.syncNow()
            check("never the observer", told(home).isEmpty && home.settlementAsk == nil && home.settlementStanding == nil
                      && home.pendingSettlement != nil, "\(told(home))")

            asked.features.sharedLedger = false
            check("nor a trip with no ledger", asked.settlementAsk == nil)
            asked.features.sharedLedger = true

            asked.confirmSettlement(proposal.id)
            await asked.syncNow()
            await asking.syncNow()
            check("and the first hears the answer",
                  told(asking) == ["\(asking.name(for: .two)) agreed. \(money) is settled."], "\(told(asking))")
            check("with nothing left waiting", asked.settlementAsk == nil && asking.settlementStanding == nil)

            asking.sync.dismissAllNotices()
            asking.add(Expense(date: asking.now, amount: 800, currency: .thb, payer: .one, split: .evenly,
                               note: "Again", country: "Thailand"))
            let second = asking.proposeSettlement(note: "Written off")!
            await asking.syncNow()
            await asked.syncNow()
            asked.cancelSettlement(second.id)
            await asked.syncNow()
            await asking.syncNow()
            check("a no is said as well", told(asking).count == 1 && told(asking)[0].contains("called off settling"),
                  "\(told(asking))")
            clean.erase()
        }

        print("— what the observer is told about where they are —")
        do {
            let fixture = CheckTrip.snapshot()
            func home(day: Int, _ change: (inout TripSnapshot) -> Void = { _ in }) -> TripStore {
                var snapshot = fixture
                snapshot.participant = .writer
                change(&snapshot)
                return TripStore(storeKey: nil, snapshot: snapshot,
                                 clock: { CheckTrip.date(day: day, hour: 20, start: fixture.start) },
                                 ritual: SilentRitualScheduler())
            }
            func unpinned(_ snapshot: inout TripSnapshot) {
                for index in snapshot.stamps.indices { snapshot.stamps[index].earnedOn = nil }
            }

            // The last pin is Chiang Mai, day 9 at 17:02.
            func note(_ day: Int) -> String { home(day: day).whereabouts.note }
            check("a pin says they're in it", home(day: 9).whereabouts.headline == "They're in\nChiang Mai",
                  home(day: 9).whereabouts.headline)
            check("since today", note(9) == "Since today. 4 places so far.", note(9))
            check("since yesterday", note(10).hasPrefix("Since yesterday. "), note(10))
            let pinned = CheckTrip.date(day: 9, start: fixture.start)
            check("from the second day, by the weekday", note(11).hasPrefix("Since \(pinned.text("EEEE")). "), note(11))
            check("and still on the sixth", note(15).hasPrefix("Since \(pinned.text("EEEE")). "), note(15))
            // Seven days on, the weekday is today's own name.
            check("and after that by the date", note(16).hasPrefix("Since \(pinned.dayMonth). "), note(16))

            // The plan is named only where it is another city, in another stop,
            // begun since the pin. Each of the next three has two of those and
            // not the third, so no one condition can go unnoticed.
            let twice = home(day: 10) {
                unpinned(&$0)
                if let index = $0.stamps.firstIndex(where: { $0.code == "BKK" }) {
                    $0.stamps[index].earnedOn = CheckTrip.date(day: 1, start: fixture.start)
                }
                $0.itinerary = ItineraryDocument(legs: [Leg(country: "Thailand", currency: .thb, segments: [
                    Segment(title: "Bangkok", startDay: 1, endDay: 5),
                    Segment(title: "Ayutthaya", startDay: 5, endDay: 9),
                    Segment(title: "Bangkok", startDay: 9, endDay: 17)
                ])])
            }
            check("back in the city they pinned, the plan adds nothing",
                  twice.whereabouts.headline == "They're in\nBangkok" && twice.currentCity == "Bangkok"
                    && !twice.whereabouts.note.contains("plan"), twice.whereabouts.note)
            // "Ayutthaya · Pai" starts on day 5, and they went to Pai first.
            let secondPlace = home(day: 6) {
                unpinned(&$0)
                guard let index = $0.stamps.firstIndex(where: { $0.code == "PAI" }) else { return }
                $0.stamps[index].earnedOn = CheckTrip.date(day: 4, start: fixture.start)
            }
            check("nor at the second place of the stop they're in",
                  secondPlace.whereabouts.headline == "They're in\nPai" && secondPlace.currentCity == "Ayutthaya"
                    && !secondPlace.whereabouts.note.contains("plan"), secondPlace.whereabouts.note)
            check("once it has moved on, the pin stands and the plan is named as the plan",
                  home(day: 22).whereabouts.headline == "They're in\nChiang Mai"
                    && note(22).hasSuffix("The plan has them in Hanoi by now."), note(22))
            let early = home(day: 16) {
                guard let index = $0.stamps.firstIndex(where: { $0.code == "CEI" }) else { return }
                $0.stamps[index].earnedOn = CheckTrip.date(day: 15, start: fixture.start)
            }
            check("a pin ahead of the plan isn't argued with",
                  early.whereabouts.headline == "They're in\nChiang Rai" && !early.whereabouts.note.contains("plan"),
                  early.whereabouts.note)

            let due = home(day: 22, unpinned)
            check("with no pin the plan's city is only due", due.whereabouts.headline == "Due in\nHanoi",
                  due.whereabouts.headline)
            check("and the line says whose word it is", due.whereabouts.note.hasPrefix("That's the plan, not a pin."),
                  due.whereabouts.note)
            let skipped = home(day: 22) {
                unpinned(&$0)
                guard let index = $0.stamps.firstIndex(where: { $0.code == "HAN" }) else { return }
                $0.stamps[index].skippedOn = CheckTrip.date(day: 21, start: fixture.start)
            }
            check("a stop they skipped is not where they're due", skipped.whereabouts.headline == "They're\naway",
                  skipped.whereabouts.headline)
            let blank = home(day: 22) {
                unpinned(&$0)
                $0.itinerary = ItineraryDocument(legs: [])
            }
            check("nor is a trip with nowhere in it", blank.whereabouts.headline == "They're\naway",
                  blank.whereabouts.headline)
            check("before they go nobody is anywhere", home(day: -3, unpinned).whereabouts.headline == "Not gone\nyet")
            check("and the line waits for the first pin",
                  home(day: -3, unpinned).whereabouts.note == "No pins yet. The first one lands when they do.",
                  home(day: -3, unpinned).whereabouts.note)
            check("and afterwards they're home", home(day: 70).whereabouts.headline == "They're\nhome")
            check("with the last pin by its date, not its age",
                  note(70) == "4 places so far. The last one landed \(pinned.dayMonth).", note(70))

            print("— whose last sync the letter composer means —")
            let shut = home(day: 22)
            check("a letter that can't leave says that, and no time",
                  shut.letterTravelNote.contains("aren't switched on") && !shut.letterTravelNote.contains("synced"),
                  shut.letterTravelNote)
            let kept = Storage.defaults.object(forKey: SyncCoordinator.stampKey)
            // The loopback box says it isn't a postal service, so one that is.
            final class OpenPost: LetterDropTransport {
                let name = "open"
                var isAvailable: Bool { true }
                var unavailableReason: String? { nil }
                func post(_ drop: LetterDrop, to recipient: Traveller, sealingTo key: Data?) async throws {}
                func collect(tripID: UUID, for recipient: Traveller,
                             opening key: Curve25519.KeyAgreement.PrivateKey?) async throws -> LetterDrop? { nil }
            }
            func posting(syncedHoursAgo hours: Double?) -> TripStore {
                let now = CheckTrip.date(day: 22, hour: 20, start: fixture.start)
                Storage.defaults.set(hours.map { now.addingTimeInterval(-$0 * 3600) }, forKey: SyncCoordinator.stampKey)
                var snapshot = fixture
                snapshot.participant = .writer
                return TripStore(storeKey: nil, snapshot: snapshot, clock: { now },
                                 sync: SyncCoordinator(transport: LoopbackSyncTransport(named: "checks-travel")),
                                 letterPost: OpenPost(),
                                 ritual: SilentRitualScheduler())
            }
            for (hours, says) in [(nil, "This phone hasn't synced yet."),
                                  (0.5, "This phone last synced less than an hour ago."),
                                  (1, "This phone last synced 1 hour ago."),
                                  (3, "This phone last synced 3 hours ago."),
                                  (50, "This phone last synced 2 days ago.")] as [(Double?, String)] {
                let line = posting(syncedHoursAgo: hours).letterTravelNote
                check("\"\(says)\"", line.hasPrefix(says + " "), line)
            }
            Storage.defaults.set(kept, forKey: SyncCoordinator.stampKey)
        }

        print("— what the Trip screen says about the other phone —")
        do {
            var snapshot = CheckTrip.snapshot()
            let phone = TripStore(storeKey: nil, snapshot: snapshot, ritual: SilentRitualScheduler())
            let said = phone.secondPhoneNote
            check("a phone that can't pair says so, by name",
                  said?.title == "\(phone.otherName)'s phone isn't connected", said?.title ?? "nil")
            check("and what that means for letters", said?.body.contains("Letters from home") == true)
            phone.letters = []
            check("which never depends on there being any", phone.secondPhoneNote?.body == said?.body)
            phone.features.letters = false
            check("a trip with letters off doesn't mention them",
                  phone.secondPhoneNote?.body.contains("etter") == false, phone.secondPhoneNote?.body ?? "nil")
            snapshot.participant = .writer
            let home = TripStore(storeKey: nil, snapshot: snapshot, ritual: SilentRitualScheduler())
            check("the observer isn't told about a phone that isn't theirs to pair", home.secondPhoneNote == nil)
        }

        print("— a reset names the keys the app uses —")
        do {
            // Four string literals were written out again in `DebugScreen`,
            // while every one of them already had a constant. Bump
            // `TripStore.storeKey` and the reset goes on clearing the old one —
            // and every screenshot after it carries the previous run's trip.
            let cleared = Storage.appKeys
            check("the reset clears the trip", cleared.contains(TripStore.storeKey))
            check("the rates", cleared.contains(RatesService.storeKey))
            check("the sync stamp", cleared.contains(SyncCoordinator.stampKey))
            check("and the shelf", cleared.contains(TripLibrary.defaultKey))
            check("and the plan", cleared.contains(TripLibrary.planKey))
            check("and names each of them once",
                  Set(cleared).count == cleared.count, "\(cleared)")
        }

        return failures
    }
}
