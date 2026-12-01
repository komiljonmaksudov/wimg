import Foundation
import WimgI18n

/// A salary a week late: "Hat sich dein Einkommen geändert?" in the Dock on
/// Übersicht (job lost, new job, benefits). Same rules and keys as Android's
/// `offerSalaryPrompts` (ReviewScreen.kt). Not answering is "Noch warten": asked
/// again a week later. "Gerade keins" switches to calendar months; when that
/// salary comes back, wimg offers the Gehaltsmonat again.
@MainActor
enum IncomeQuestion {
    /// Days a salary is late before wimg asks.
    static let askDays = 7
    /// "<expected salary date>|<day asked>".
    private static let askedKey = "wimg_income_asked"
    /// Date of the last salary before "Gerade keins".
    private static let pausedKey = "wimg_income_paused"

    private static func isoDaysAgo(_ n: Int) -> String {
        WimgDates.iso(Calendar(identifier: .gregorian).date(byAdding: .day, value: -n, to: Date()) ?? Date())
    }

    static func offer(_ p: Periods, onChooseIncome: @escaping () -> Void) {
        guard Dock.shared.row == nil, let sal = p.salary else { return }
        let d = UserDefaults.standard
        let next = sal.next ?? ""
        let last = sal.last ?? ""
        if p.isSalary, (sal.overdue_days ?? 0) >= askDays {
            let asked = d.string(forKey: askedKey)?.split(separator: "|").map(String.init)
            guard asked == nil || asked?.first != next || (asked?.count ?? 0) < 2 || asked![1] <= isoDaysAgo(askDays) else { return }
            d.set("\(next)|\(isoDaysAgo(0))", forKey: askedKey)
            Dock.shared.show(DockRow(
                kind: .prompt, title: L("Hat sich dein Einkommen geändert?"),
                sub: L("Gehalt von %s seit %d Tagen nicht da", sal.name, sal.overdue_days ?? 0),
                action: L("Anderes Einkommen"), onAction: onChooseIncome,
                action2: L("Gerade keins"), onAction2: {
                    d.set(last, forKey: pausedKey)
                    setMode("calendar")
                },
                systemImage: "wallet.bifold"))
            return
        }
        if let paused = d.string(forKey: pausedKey), p.isCalendar, last > paused {
            d.removeObject(forKey: pausedKey)
            Dock.shared.show(DockRow(
                kind: .prompt, title: L("Gehalt von %s ist wieder da", sal.name), sub: L("Wieder von Gehalt zu Gehalt rechnen?"),
                action: L("Ja"), onAction: { setMode("salary") },
                action2: L("Nein"), onAction2: {},
                systemImage: "wallet.bifold"))
        }
    }

    private static func setMode(_ mode: String) {
        Task {
            await Task.detached { try? LibWimg.setPeriodMode(mode) }.value
            await PeriodState.shared.reload()
            Changes.bump()
        }
    }
}
