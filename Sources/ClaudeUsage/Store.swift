import Foundation
import Observation
import ServiceManagement
import SwiftUI
import os
import ClaudeUsageKit

private let log = Logger(subsystem: "com.laszlo.ClaudeUsage", category: "store")

// which usage window the menu-bar readout tracks. auto = whichever is closest to running out.
enum MenuMetric: String, CaseIterable, Identifiable {
    case auto, session, weekly
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Auto"
        case .session: return "Session (5h)"
        case .weekly: return "Weekly (7d)"
        }
    }
    var short: String { rawValue }
}

// single source of truth for the whole app: the account list, their latest usage,
// polling, and the little settings the menu bar reads.
@MainActor
@Observable
final class UsageStore {
    var states: [AccountState] = []
    var lastRefresh: Date?
    var isRefreshing = false

    // settings (persisted)
    var refreshMinutes: Int {
        didSet { UserDefaults.standard.set(refreshMinutes, forKey: "refreshMinutes"); restartTimer() }
    }
    var showPercentInMenuBar: Bool {
        didSet { UserDefaults.standard.set(showPercentInMenuBar, forKey: "showPercent") }
    }
    var menuBarMetric: MenuMetric {
        didSet { UserDefaults.standard.set(menuBarMetric.rawValue, forKey: "menuBarMetric") }
    }
    var percentStyle: PercentStyle {
        didSet { UserDefaults.standard.set(percentStyle.rawValue, forKey: "percentStyle") }
    }
    // backed by the OS login-item registration, not UserDefaults (the system is the truth).
    var launchAtLogin: Bool {
        didSet {
            guard !applyingLaunch, launchAtLogin != oldValue else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() }
                else { try SMAppService.mainApp.unregister() }
            } catch {
                log.error("launch-at-login toggle failed: \(error.localizedDescription, privacy: .public)")
                applyingLaunch = true; launchAtLogin = oldValue; applyingLaunch = false  // revert w/o recursing
            }
        }
    }
    private var applyingLaunch = false

    private var login: LoginController?
    private var timerTask: Task<Void, Never>?

    init() {
        let d = UserDefaults.standard
        refreshMinutes = (d.object(forKey: "refreshMinutes") as? Int) ?? 5
        showPercentInMenuBar = (d.object(forKey: "showPercent") as? Bool) ?? true
        menuBarMetric = MenuMetric(rawValue: d.string(forKey: "menuBarMetric") ?? "") ?? .session
        percentStyle = PercentStyle(rawValue: d.string(forKey: "percentStyle") ?? "") ?? .used
        launchAtLogin = SMAppService.mainApp.status == .enabled  // init assignment skips didSet
        states = KeychainStore.load().map { AccountState(account: $0) }
    }

    // MARK: derived menu-bar signal

    // used-% for the selected metric (session by default), for one account.
    private func metricUsed(_ s: AccountState) -> Double? {
        guard let snap = s.snapshot else { return nil }
        switch menuBarMetric {
        case .session: return snap.session?.used
        case .weekly: return snap.weeklyAll?.used
        case .auto:
            // per-model caps count too — a maxed-out fable blocks you just the same.
            // named windows only: `windows` also holds whatever else the api sends, with no bar in the panel
            let candidates = [snap.session, snap.weeklyAll] + snap.weeklyScoped.map { $0.window }
            return candidates.compactMap { $0?.used }.max()
        }
    }

    // per-account readout for the stacked 2-account menu-bar view.
    var menuBarItems: [(initial: String, used: Double?)] {
        states.map { ($0.account.initial, metricUsed($0)) }
    }

    // tightest usage across accounts drives the single-line icon (worst case first).
    var worstUsed: Double? { states.compactMap(metricUsed).max() }

    // MARK: accounts

    func addAccount() {
        let controller = LoginController { [weak self] result in
            Task { @MainActor in
                self?.login = nil
                if case .success(let account) = result { self?.upsert(account) }
            }
        }
        login = controller
        controller.present()
    }

    private func upsert(_ account: Account) {
        if let i = states.firstIndex(where: { $0.account.id == account.id }) {
            states[i].account = account
            states[i].error = nil
        } else {
            states.append(AccountState(account: account))
        }
        persist()
        Task { await refresh(account.id) }
    }

    func remove(_ id: String) {
        states.removeAll { $0.account.id == id }
        persist()
    }

    private func persist() {
        KeychainStore.save(states.map { $0.account })
    }

    // MARK: refresh

    func refreshAll() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        await withTaskGroup(of: Void.self) { group in
            for s in states { group.addTask { await self.refresh(s.account.id) } }
        }
        lastRefresh = Date()
        isRefreshing = false
    }

    // in-memory on purpose: a fresh launch re-checks every account's plan once
    private var identityCheckedAt: [String: Date] = [:]
    private static let identityRecheck: TimeInterval = 6 * 3600

    func refresh(_ id: String) async {
        guard let i = states.firstIndex(where: { $0.account.id == id }) else { return }
        states[i].loading = true
        let account = states[i].account
        do {
            let snap = try await ClaudeAPI.fetchUsage(orgUuid: account.orgUuid, cookies: account.cookies, userAgent: account.userAgent)
            guard let j = states.firstIndex(where: { $0.account.id == id }) else { return }
            states[j].snapshot = snap
            states[j].error = nil
            states[j].loading = false

            // self-heal the plan label for accounts stored before tier detection improved
            // (incl. generic "raven" → try to pin the specific Max tier)
            // plans change (pro → max upgrade), so a "known" tier still gets re-checked once per
            // launch and then every few hours — otherwise the login-time tier sticks forever
            let stale = identityCheckedAt[id].map { Date().timeIntervalSince($0) > Self.identityRecheck } ?? true
            if stale || states[j].account.displayPlan == .unknown || states[j].account.name.isEmpty || states[j].account.planTier == "raven",
               let ident = try? await ClaudeAPI.fetchIdentity(cookies: account.cookies, userAgent: account.userAgent),
               let k = states.firstIndex(where: { $0.account.id == id }) {
                identityCheckedAt[id] = Date()
                if states[k].account.planTier != ident.planTier || states[k].account.name.isEmpty {
                    states[k].account.planTier = ident.planTier
                    if states[k].account.name.isEmpty { states[k].account.name = ident.name }
                    persist()
                }
            }
        } catch {
            guard let j = states.firstIndex(where: { $0.account.id == id }) else { return }
            states[j].error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            states[j].loading = false
        }
    }

    // MARK: polling

    func start() {
        restartTimer()
        Task { await refreshAll() }
    }

    private func restartTimer() {
        timerTask?.cancel()
        let interval = UInt64(max(1, refreshMinutes)) * 60 * 1_000_000_000
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                if Task.isCancelled { break }
                await self?.refreshAll()
            }
        }
    }
}
