import SwiftUI
import WimgI18n

struct TourStepDef: Decodable {
    let target: String
    let title: String
    let text: String
    let event: String
}

struct TourEndDef: Decodable {
    let title: String
    let text: String
    let `where`: String
}

struct TourDef: Decodable, Identifiable {
    let id: String
    let title: String
    let desc: String
    /// Extra search words (Suche finds the tour by them).
    let words: String?
    let seconds: Int
    let steps: [TourStepDef]
    let end: TourEndDef
}

/// The running tour. Step logic is libwimg's (wimg_tour_step), shared with Android.
@MainActor @Observable
final class TourState {
    static let shared = TourState()
    private(set) var tour: TourDef?
    /// 0-based; = steps when done; -1 when skipped.
    private(set) var step = 0
    /// Where each target is (window coordinates); missing = not on screen.
    var bounds: [String: CGRect] = [:]
    /// The tip card, so its buttons get touches (TourWindow).
    var tipFrame: CGRect = .zero

    func start(_ id: String) {
        tour = LibWimg.tourGet(id)
        step = 0
        bounds = [:]
    }

    func clear() {
        tour = nil
        step = 0
        bounds = [:]
        tipFrame = .zero
    }

    func send(_ event: String) {
        guard Practice.active, let id = tour?.id else { return }
        step = LibWimg.tourStep(id, step: step, event: event)
    }

    var current: TourStepDef? {
        guard let t = tour, step >= 0, step < t.steps.count else { return nil }
        return t.steps[step]
    }

    var finished: Bool { tour != nil && (step < 0 || step >= (tour?.steps.count ?? 0)) }

    /// The marked spot (padded) if its target is on screen.
    func hole(in screen: CGRect) -> CGRect? {
        guard let s = current, let r = bounds[s.target], r.intersects(screen), r.width > 0 else { return nil }
        return r.insetBy(dx: -8, dy: -8)
    }

    /// Does the tour window take this touch? The tip and the end card do, and
    /// everything around a visible marked spot (swallowed, so nobody wanders
    /// off). The marked spot itself and a screen without one go to the app.
    func catches(_ p: CGPoint, screen: CGRect) -> Bool {
        if finished { return true }
        if tipFrame.contains(p) { return true }
        guard let h = hole(in: screen) else { return false }
        return !h.contains(p)
    }
}

/// What the real screens report. Nothing outside practice.
enum TourEvents {
    @MainActor static func emit(_ name: String) {
        if Practice.active { TourState.shared.send(name) }
    }
}

private struct TourTarget: ViewModifier {
    let id: String
    func body(content: Content) -> some View {
        content.background(
            GeometryReader { g in
                Color.clear
                    .onAppear { TourState.shared.bounds[id] = g.frame(in: .global) }
                    .onChange(of: g.frame(in: .global)) { _, f in TourState.shared.bounds[id] = f }
                    .onDisappear { TourState.shared.bounds[id] = nil }
            }
        )
    }
}

extension View {
    /// Marks a tour target (nil: none). Only does something in practice.
    @ViewBuilder
    func tourTarget(_ id: String?) -> some View {
        if let id, Practice.active { modifier(TourTarget(id: id)) } else { self }
    }
}

/// Once per tour, on Übersicht: "Neu: Zeig's mir" in the Dock (Android: offerTour).
@MainActor
func offerTour() {
    guard !Practice.active, Dock.shared.row == nil else { return }
    let key = "wimg_tours_offered"
    let offered = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    guard let t = LibWimg.tourList().first(where: { !offered.contains($0.id) }) else { return }
    let done = { UserDefaults.standard.set(Array(offered.union([t.id])), forKey: key) }
    Dock.shared.show(DockRow(kind: .prompt, title: L("Neu: Zeig's mir"), sub: L(t.title),
                             action: L("Zeig's mir"), onAction: { done(); PracticeSession.shared.start(t.id) },
                             action2: L("Später"), onAction2: { done() }))
}
