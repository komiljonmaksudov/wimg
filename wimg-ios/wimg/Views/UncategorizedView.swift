import SwiftUI
import WimgI18n

/// Übersicht › Unkategorisiert (Android UncategorizedScreen): spending without
/// a category, by merchant, largest first. One category for a merchant sorts
/// all its bookings and is learned for new ones (wimg_set_category on the
/// group's newest booking).
struct UncategorizedView: View {
    let account: String?
    /// The period Übersicht showed (nil: all time); the list adds up to its row.
    var period: TxPeriod? = nil
    /// At most this many merchants; the rest are in "Alle Umsätze ohne Kategorie".
    private let maxRows = 100

    @State private var groups: [UncatGroup]?
    @State private var open: UncatGroup?

    init(account: String?, period: TxPeriod? = nil) {
        self.account = account
        self.period = period
        _groups = State(initialValue: UncatCache.get(account, period))
    }

    var body: some View {
        BandScreen(title: L("Unkategorisiert"), pushed: true) {
            if let period { Text(period.label).wimgStyle(WimgType.bandOver).foregroundStyle(Wimg.bandSub) }
            Text(L("Eine Kategorie gilt für alle Umsätze dieses Händlers, auch für neue."))
                .wimgStyle(WimgType.desc).foregroundStyle(Wimg.bandSub)
        } sheet: {
            if let groups {
                if groups.isEmpty {
                    QuietLine(text: L("Alle Ausgaben haben eine Kategorie."))
                } else {
                    GroupLabel(text: (groups.count == 1 ? L("1 Händler ohne Kategorie") : L("%d Händler ohne Kategorie", groups.count))
                        + " · " + amountText(abs(groups.reduce(0) { $0 + $1.total }), showPlus: false))
                    WimgGroup {
                        ForEach(Array(groups.prefix(maxRows).enumerated()), id: \.element.key) { i, g in
                            if i > 0 { RowDivider() }
                            WimgRow(title: g.title, desc: g.count == 1 ? L("1 Umsatz") : L("%d Umsätze", g.count),
                                    chevron: true, action: { open = g; TourEvents.emit("uncat.picker.open") }) {
                                EmptyView()
                            } trailing: {
                                Amount(euros: abs(g.total), color: Wimg.text, showPlus: false)
                            }
                            .tourTarget(i == 0 ? "uncat.row.0" : nil)
                        }
                    }
                }
                WimgGroup {
                    WimgRow(title: L("Alle Umsätze ohne Kategorie"), chevron: true, action: showAll) { EmptyView() } trailing: { EmptyView() }
                }
                .padding(.top, 8)
            }
        }
        .task { TourEvents.emit("nav.uncategorized"); await load() }
        .onReceive(NotificationCenter.default.publisher(for: .wimgDataChanged)) { _ in Task { await load() } }
        .sheet(item: $open) { g in
            CategorySheet(title: g.title, detail: g.count == 1 ? L("1 Umsatz") : L("%d Umsätze", g.count),
                          amount: g.total, current: 0) { cat in
                open = nil
                sort(g, cat)
            }
        }
    }

    private func load() async {
        let acct = account, from = period?.from, to = period?.to
        let p = period
        groups = await Task.detached {
            let g = LibWimg.getUncategorized(account: acct, from: from, to: to)
            UncatCache.put(acct, p, g)
            return g
        }.value
    }

    private func sort(_ g: UncatGroup, _ category: Int) {
        guard category != 0 else { return }
        let others = (try? LibWimg.setCategory(id: g.id, category: UInt8(category))) ?? 0
        Changes.bump()
        TourEvents.emit("uncat.sorted")
        let label = L(WimgCategory.from(category).name)
        Dock.shared.undo(L("%s sortiert", g.title), sub: others > 0 ? "\(label) · " + L("+%d weitere", others) : label) {
            _ = LibWimg.undo()
            Changes.bump()
            TourEvents.emit("undo.done")
        }
    }

    private func showAll() {
        TxTarget.shared.category = 0
        TxTarget.shared.period = period
        AppNav.shared.open(.transactions)
    }
}

/// The list behind Übersicht's Unkategorisiert row, loaded with Home's data so a
/// tap shows it at once (it used to open empty until libwimg was free).
enum UncatCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lists: [String: [UncatGroup]] = [:]

    private static func key(_ account: String?, _ period: TxPeriod?) -> String { (account ?? "") + ":" + (period?.key ?? "") }

    static func get(_ account: String?, _ period: TxPeriod?) -> [UncatGroup]? {
        lock.lock(); defer { lock.unlock() }
        return lists[key(account, period)]
    }

    static func put(_ account: String?, _ period: TxPeriod?, _ groups: [UncatGroup]) {
        lock.lock(); defer { lock.unlock() }
        lists[key(account, period)] = groups
    }

    /// Off the main thread (Home's loader).
    static func prefetch(_ account: String?, _ period: TxPeriod) {
        put(account, period, LibWimg.getUncategorized(account: account, from: period.from, to: period.to))
    }
}
