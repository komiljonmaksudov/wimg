import SwiftUI
import UIKit

/// Practice for "Zeig's mir" tours (docs/show-me-tours.md), iOS form.
///
/// iOS can't start a second copy of the app, so a tour swaps the database:
/// the real one is closed, a practice database in a fresh temporary folder is
/// opened under libwimg's guard (wimg_practice_begin: nothing outside that
/// folder opens, sync and bank calls refuse) and filled with made-up data.
/// The app's settings are saved before and put back afterwards, also after a
/// crash (`recoverAfterCrash` at launch). Sync, widgets, background refresh
/// and notices check `Practice.active` and stay quiet. Leaving (Fertig,
/// Überspringen, going to the background) closes the practice database,
/// deletes the folder and opens the real database again.
enum Practice {
    /// Read from any thread (sync actor, background task, widget writer).
    nonisolated(unsafe) static var active = false

    static var stateFile: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("practice-settings.plist")
    }

    /// At launch, before the database opens: if a tour didn't end (crash, kill),
    /// put the real settings back and delete its folders.
    static func recoverAfterCrash() {
        if let data = try? Data(contentsOf: stateFile),
           let saved = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let id = Bundle.main.bundleIdentifier {
            UserDefaults.standard.setPersistentDomain(saved, forName: id)
        }
        try? FileManager.default.removeItem(at: stateFile)
        let tmp = FileManager.default.temporaryDirectory
        for f in (try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? [] where f.hasPrefix("practice-") {
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(f))
        }
    }
}

@MainActor @Observable
final class PracticeSession {
    static let shared = PracticeSession()
    private(set) var running = false
    /// Changes on "Neu starten": the practice screens are rebuilt from scratch.
    private(set) var generation = 0
    private var dir: URL?
    private var savedTab: AppTab = .overview

    func start(_ tourId: String) {
        guard !running, let id = Bundle.main.bundleIdentifier else { return }
        // 1. The real settings, kept in a file too (a crash puts them back at launch).
        let saved = UserDefaults.standard.persistentDomain(forName: id) ?? [:]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0),
              (try? data.write(to: Practice.stateFile, options: .atomic)) != nil else { return }
        // 2. Nothing leaves the phone from here on.
        Practice.active = true
        Task { await SyncService.shared.disconnectWebSocket() }
        // 3. The practice database, under libwimg's guard.
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("practice-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        LibWimg.close()
        guard LibWimg.practiceBegin(dir: d.path) else { return finish() }
        LibWimg.pathOverride = d.appendingPathComponent("wimg.db").path
        guard (try? LibWimg.initialize()) != nil else { return finish() }
        dir = d
        LibWimg.seedDemo()
        UserDefaults.standard.set(true, forKey: OnboardingKey.completed)
        savedTab = AppNav.shared.tab
        AppNav.shared.tab = .overview
        TourState.shared.start(tourId)
        running = true
        TourWindow.shared.show()
        Changes.bump()
    }

    /// "Neu starten": fresh made-up data, fresh screens, step 1.
    func reset() {
        guard running, let d = dir else { return }
        LibWimg.close()
        for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: d.appendingPathComponent("wimg.db").path + s) }
        try? LibWimg.initialize()
        LibWimg.seedDemo()
        TourState.shared.send("reset")
        TourState.shared.bounds = [:]
        AppNav.shared.tab = .overview
        generation += 1
        Changes.bump()
    }

    /// Fertig, Überspringen, background: back to the real app.
    func finish() {
        TourWindow.shared.hide()
        LibWimg.practiceEnd()
        if let d = dir { try? FileManager.default.removeItem(at: d) }
        dir = nil
        LibWimg.pathOverride = nil
        try? LibWimg.initialize()
        if let data = try? Data(contentsOf: Practice.stateFile),
           let saved = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let id = Bundle.main.bundleIdentifier {
            UserDefaults.standard.setPersistentDomain(saved, forName: id)
        }
        try? FileManager.default.removeItem(at: Practice.stateFile)
        // A tour taken counts as offered: its hint in the Dock doesn't come back.
        if let t = TourState.shared.tour?.id {
            let key = "wimg_tours_offered"
            let offered = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
            UserDefaults.standard.set(Array(offered.union([t])), forKey: key)
        }
        Practice.active = false
        running = false
        TourState.shared.clear()
        AppNav.shared.tab = savedTab
        Changes.bump()
        Task {
            let sync = SyncService.shared
            if await sync.isEnabled {
                await sync.connectWebSocket()
                _ = try? await sync.pull()
            }
        }
    }
}
