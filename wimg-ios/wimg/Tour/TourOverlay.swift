import SwiftUI
import UIKit
import WimgI18n

/// The tour sits in its own window above everything: the category picker is a
/// sheet, which iOS always draws above the app's own views. The window only
/// takes the touches `TourState.catches` says; the rest reach the app.
@MainActor
final class TourWindow {
    static let shared = TourWindow()
    private var window: PassWindow?

    func show() {
        guard window == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let w = PassWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        w.backgroundColor = .clear
        let host = UIHostingController(rootView: TourOverlay())
        host.view.backgroundColor = .clear
        w.rootViewController = host
        w.isHidden = false
        window = w
    }

    func hide() {
        window?.isHidden = true
        window = nil
    }
}

private final class PassWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let take = MainActor.assumeIsolated { TourState.shared.catches(point, screen: bounds) }
        return take ? super.hitTest(point, with: event) : nil
    }
}

/// Where the tip goes (top edge): below the marked spot if it fits above the
/// tab bar, else above it, else at the top. Same rule as Android's placeTip.
func placeTip(target: CGRect?, screenH: CGFloat, tipH: CGFloat, top: CGFloat, barH: CGFloat, gap: CGFloat) -> CGFloat {
    guard let t = target else { return top }
    if t.maxY + gap + tipH <= screenH - barH { return t.maxY + gap }
    if t.minY - gap - tipH >= top { return t.minY - gap - tipH }
    return top
}

struct TourOverlay: View {
    private var state: TourState { TourState.shared }
    @State private var tipH: CGFloat = 120

    var body: some View {
        GeometryReader { g in
            let screen = CGRect(origin: .zero, size: g.size)
            ZStack(alignment: .topLeading) {
                if state.finished {
                    if state.step < 0 {
                        Color.clear.onAppear { PracticeSession.shared.finish() }
                    } else if let end = state.tour?.end {
                        endCard(end)
                    }
                } else if let s = state.current {
                    let hole = state.hole(in: screen)
                    if let hole {
                        Path { p in
                            p.addRect(screen)
                            p.addRoundedRect(in: hole, cornerSize: CGSize(width: 16, height: 16))
                        }
                        .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                        .allowsHitTesting(false)
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(Wimg.accent, lineWidth: 2)
                            .frame(width: hole.width, height: hole.height)
                            .offset(x: hole.minX, y: hole.minY)
                            .allowsHitTesting(false)
                    }
                    let y = placeTip(target: hole, screenH: g.size.height, tipH: tipH,
                                     top: g.safeAreaInsets.top + 12, barH: 110, gap: 12)
                    tip(s, n: state.tour?.steps.count ?? 0, offScreen: hole == nil)
                        .offset(y: y)
                }
            }
        }
        .ignoresSafeArea()
    }

    private func tip(_ s: TourStepDef, n: Int, offScreen: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("\(state.step + 1) / \(n)").wimgStyle(WimgType.chip).foregroundStyle(Wimg.text2)
                Text(L(s.title)).wimgStyle(WimgType.rowTitle).foregroundStyle(Wimg.text)
            }
            Text(offScreen ? L("Geh zurück, bis du die markierte Stelle wieder siehst.") + "\n" + L(s.text) : L(s.text))
                .wimgStyle(WimgType.body).foregroundStyle(Wimg.text)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 18) {
                Button(L("Neu starten")) { PracticeSession.shared.reset() }
                    .wimgStyle(WimgType.chip).foregroundStyle(Wimg.accent)
                Button(L("Überspringen")) { TourState.shared.send("skip") }
                    .wimgStyle(WimgType.chip).foregroundStyle(Wimg.text2)
            }
            .padding(.top, 4)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Wimg.card, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Wimg.line, lineWidth: 1))
        .padding(.horizontal, 16)
        .background(GeometryReader { tg in
            Color.clear
                .onAppear { tipH = tg.size.height; TourState.shared.tipFrame = tg.frame(in: .global) }
                .onChange(of: tg.frame(in: .global)) { _, f in tipH = f.height; TourState.shared.tipFrame = f }
        })
    }

    private func endCard(_ end: TourEndDef) -> some View {
        ZStack {
            Color.black.opacity(0.55)
            VStack(alignment: .leading, spacing: 10) {
                Text(L(end.title)).wimgStyle(WimgType.sheetTitle).foregroundStyle(Wimg.text)
                Text(L(end.text)).wimgStyle(WimgType.body).foregroundStyle(Wimg.text)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L("Zu finden: %s", L(end.where))).wimgStyle(WimgType.desc).foregroundStyle(Wimg.text2)
                Button { PracticeSession.shared.finish() } label: {
                    Text(L("Fertig")).wimgStyle(WimgType.rowTitle).foregroundStyle(Wimg.inkText)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(Wimg.ink, in: Capsule())
                }
                .padding(.top, 8)
            }
            .padding(20)
            .background(Wimg.card, in: RoundedRectangle(cornerRadius: 22))
            .padding(24)
        }
    }
}
