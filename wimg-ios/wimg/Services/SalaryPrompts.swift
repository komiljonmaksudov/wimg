import Foundation
import WimgI18n

/// Gehaltsmonat questions on Übersicht, in the Dock, at most one at a time.
/// Same rules, order and keys as Android's `offerSalaryPrompts`
/// (ReviewScreen.kt):
/// 1. A salary a week late: "Hat sich dein Einkommen geändert?" (job lost, new
///    job, benefits). Not answering is "Noch warten": asked again a week later.
///    "Gerade keins" switches to calendar months.
/// 2. That salary came back after "Gerade keins": offer the Gehaltsmonat again.
/// 3. A salary wimg found but nobody confirmed: "Ist das dein Gehalt?"
/// 4. A period just ended (salary or fixed day): its Rückblick.
/// 5. Income in salary mode that doesn't start a period: "Ist Gehalt".
@MainActor
enum SalaryPrompts {
    /// Days a salary is late before wimg asks.
    static let askDays = 7
    /// "<expected salary date>|<day asked>".
    private static let askedKey = "wimg_income_asked"
    /// Date of the last salary before "Gerade keins".
    private static let pausedKey = "wimg_income_paused"
    /// `from` of the last period whose end was shown.
    private static let periodSeenKey = "wimg_period_seen"
    /// Ids of extra incomes already shown.
    private static let incomeSeenKey = "wimg_income_seen"
    /// Salary keys asked about since the app started ("Ist das dein Gehalt?").
    private static var askedThisSession = Set<String>()

    private static func isoDaysAgo(_ n: Int) -> String {
        WimgDates.iso(Calendar(identifier: .gregorian).date(byAdding: .day, value: -n, to: Date()) ?? Date())
    }

    /// Shows one question if one is due. `onChooseIncome` opens the payer list.
    static func offer(_ p: Periods, account: String?, onChooseIncome: @escaping () -> Void) async {
        guard Dock.shared.row == nil else { return }
        let d = UserDefaults.standard
        let wallet = "wallet.bifold"

        if let sal = p.salary {
            let next = sal.next ?? ""
            let last = sal.last ?? ""
            if p.isSalary, (sal.overdue_days ?? 0) >= askDays {
                let asked = d.string(forKey: askedKey)?.split(separator: "|").map(String.init)
                if asked == nil || asked?.first != next || (asked?.count ?? 0) < 2 || asked![1] <= isoDaysAgo(askDays) {
                    d.set("\(next)|\(isoDaysAgo(0))", forKey: askedKey)
                    Dock.shared.show(DockRow(
                        kind: .prompt, title: L("Hat sich dein Einkommen geändert?"),
                        sub: L("Gehalt von %s seit %d Tagen nicht da", sal.name, sal.overdue_days ?? 0),
                        action: L("Anderes Einkommen"), onAction: onChooseIncome,
                        action2: L("Gerade keins"), onAction2: {
                            d.set(last, forKey: pausedKey)
                            setMode("calendar")
                        },
                        systemImage: wallet))
                    return
                }
            }
            if let paused = d.string(forKey: pausedKey), p.isCalendar, last > paused {
                d.removeObject(forKey: pausedKey)
                Dock.shared.show(DockRow(
                    kind: .prompt, title: L("Gehalt von %s ist wieder da", sal.name), sub: L("Wieder von Gehalt zu Gehalt rechnen?"),
                    action: L("Ja"), onAction: { setMode("salary") },
                    action2: L("Nein"), onAction2: {},
                    systemImage: wallet))
                return
            }
            if sal.confirmed != true, askedThisSession.insert(sal.key).inserted {
                let switchToSalary = p.chosen == "calendar"
                Dock.shared.show(DockRow(
                    kind: .prompt, title: L("Ist das dein Gehalt?"),
                    sub: L("%s · %d× um den %d.", sal.name, sal.count ?? 0, sal.day ?? 0),
                    action: L("Ja"), onAction: {
                        answer(sal.key, .yes, thenMode: switchToSalary ? "salary" : nil)
                    },
                    action2: L("Nein"), onAction2: { answer(sal.key, .no, thenMode: nil) },
                    systemImage: wallet))
                return
            }
        }

        if p.isCalendar { return }
        guard let cur = p.current else { return }
        let daysIn = HomeSelection.period(cur).daysIn
        if p.periods.count > 1, daysIn <= 10, d.string(forKey: periodSeenKey) != p.periods[1].from {
            let prev = p.periods[1]
            d.set(prev.from, forKey: periodSeenKey)
            let s = await Task.detached { LibWimg.getSummaryRange(from: prev.from, to: prev.to, account: account) }.value
            let net = (s?.income ?? 0) - abs(s?.expenses ?? 0)
            let netText = net >= 0 ? L("%s übrig", amountText(net, showPlus: false)) : L("%s zu viel", amountText(-net, showPlus: false))
            let range = PeriodLabels.short(prev)
            let title: String, sub: String
            if p.isSalary, daysIn <= 1, (cur.early_days ?? 0) > 0 {
                title = L("Gehalt schon heute da"); sub = L("Zeitraum davor: %d Tage", prev.days)
            } else if p.isSalary {
                title = L("Gehalt ist da: Rückblick fertig"); sub = "\(range) · \(netText)"
            } else {
                title = L("Dein Monat bis zum %d. ist fertig", Int(prev.to.suffix(2)) ?? 0); sub = "\(range) · \(netText)"
            }
            guard Dock.shared.row == nil else { return }
            Dock.shared.show(DockRow(
                kind: .prompt, title: title, sub: sub,
                action: L("Ansehen"), onAction: { AppNav.shared.openReview(period: prev.from) },
                systemImage: p.isSalary ? wallet : nil))
            return
        }

        if p.isSalary {
            let seen = d.stringArray(forKey: incomeSeenKey) ?? []
            let weekAgo = isoDaysAgo(7)
            guard let inc = p.other_income.first(where: { !seen.contains($0.id) && $0.date >= weekAgo }) else { return }
            d.set(Array(seen.suffix(40)) + [inc.id], forKey: incomeSeenKey)
            Dock.shared.show(DockRow(
                kind: .prompt, title: L("%s von %s", amountText(inc.amount), inc.title ?? ""), sub: L("Einnahme, kein neuer Zeitraum"),
                action: L("Ist Gehalt"), onAction: { if let key = inc.key { answer(key, .yes, thenMode: nil) } },
                timeout: 10, systemImage: "arrow.uturn.backward"))
        }
    }

    private static func answer(_ key: String, _ a: LibWimg.SalaryAnswer, thenMode mode: String?) {
        Task {
            await Task.detached {
                try? LibWimg.answerSalary(key: key, a)
                if let mode { try? LibWimg.setPeriodMode(mode) }
            }.value
            await PeriodState.shared.reload()
            Changes.bump()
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
