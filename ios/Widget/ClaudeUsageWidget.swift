import WidgetKit
import SwiftUI
import ClaudeUsageKit

// MARK: - timeline

struct UsageEntry: TimelineEntry {
    var date: Date
    var payload: WidgetPayload
    var stale: Bool          // drawn from the app's last handoff rather than a live fetch
    var unconfigured: Bool   // no app group / keychain group — nothing to show, ever
    var style: PercentStyle = SharedStore.percentStyle
    var weekly: Bool = SharedStore.tracksWeekly
}

struct Provider: TimelineProvider {
    // how long between refreshes. widgets get a limited daily budget, so 20 min is about as
    // tight as it's worth asking for.
    private let cadence: TimeInterval = 20 * 60

    func placeholder(in context: Context) -> UsageEntry {
        UsageEntry(date: Date(), payload: .preview, stale: false, unconfigured: false)
    }

    func getSnapshot(in context: Context, completion: @escaping (UsageEntry) -> Void) {
        if context.isPreview {
            completion(UsageEntry(date: Date(), payload: .preview, stale: false, unconfigured: false))
        } else {
            Task { completion(await entry()) }
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<UsageEntry>) -> Void) {
        Task {
            let e = await entry()
            completion(Timeline(entries: [e], policy: .after(Date().addingTimeInterval(cadence))))
        }
    }

    // prefer a live fetch with the shared-keychain sessions; fall back to whatever the app
    // last left in the app group. both need a paid-team capability, hence `unconfigured`.
    private func entry() async -> UsageEntry {
        AppConfig.bootstrap()
        let accounts = KeychainStore.load()

        if !accounts.isEmpty {
            var rows: [WidgetPayload.Row] = []
            for a in accounts {
                let snap = try? await ClaudeAPI.fetchUsage(orgUuid: a.orgUuid, cookies: a.cookies, userAgent: a.userAgent)
                rows.append(WidgetPayload.Row(
                    id: a.id, initial: a.initial,
                    name: a.name.isEmpty ? a.email : a.name,
                    planLabel: a.displayPlan.label,
                    sessionUsed: snap?.session?.used, sessionResets: snap?.session?.resetsAt,
                    weeklyUsed: snap?.weeklyAll?.used, weeklyResets: snap?.weeklyAll?.resetsAt,
                    extra: snap?.extra, scoped: snap?.widgetScoped))
            }
            return UsageEntry(date: Date(), payload: WidgetPayload(rows: rows), stale: false, unconfigured: false)
        }

        if let cached = SharedStore.load() {
            return UsageEntry(date: Date(), payload: cached, stale: true, unconfigured: false)
        }
        let nothingWired = !SharedStore.isConfigured && KeychainStore.accessGroup == nil
        return UsageEntry(date: Date(), payload: WidgetPayload(rows: []), stale: false, unconfigured: nothingWired)
    }
}

// MARK: - views

struct ClaudeUsageWidgetView: View {
    @Environment(\.widgetFamily) private var family
    var entry: UsageEntry

    // the window the app's "Tracks" setting picked — session or weekly
    private func used(_ r: WidgetPayload.Row) -> Double? { entry.weekly ? r.weeklyUsed : r.sessionUsed }
    private func resets(_ r: WidgetPayload.Row) -> Date? { entry.weekly ? r.weeklyResets : r.sessionResets }
    private var windowName: String { entry.weekly ? "weekly" : "session" }

    // worst-case account drives every compact family — the tightest limit is the one that
    // actually bites.
    private var worst: WidgetPayload.Row? {
        entry.payload.rows.max { (used($0) ?? -1) < (used($1) ?? -1) }
    }

    var body: some View {
        content.containerBackground(.fill.tertiary, for: .widget)
    }

    @ViewBuilder private var content: some View {
        if entry.unconfigured {
            unconfiguredView
        } else if entry.payload.rows.isEmpty {
            Text("Open Claude Usage to sign in")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        } else {
            switch family {
            case .accessoryCircular:    circular
            case .accessoryRectangular: rectangular
            case .systemMedium, .systemLarge: medium
            default:                    small
            }
        }
    }

    private var unconfiguredView: some View {
        VStack(spacing: 4) {
            Image(systemName: "lock.badge.exclamationmark").foregroundStyle(.secondary)
            Text("Needs an app group").font(.caption2.weight(.semibold))
            Text("paid dev account").font(.caption2).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
    }

    // MARK: families

    private var small: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Claude").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            if let r = worst {
                Text(pct(used(r)))
                    .font(.system(size: 34, weight: .semibold).monospacedDigit())
                    .foregroundStyle(usageTint(used: used(r) ?? 0))
                Text("\(windowName) \(entry.style.label.lowercased())").font(.caption2).foregroundStyle(.secondary)
                scopedCaption(r)
                Spacer(minLength: 0)
                if let reset = resets(r) {
                    Text(resetText(reset)).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var medium: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(entry.payload.rows.prefix(3)) { r in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(r.initial)
                            .font(.caption2.weight(.bold)).foregroundStyle(.white)
                            .frame(width: 18, height: 18)
                            .background(.tint, in: Circle())
                        Text(r.name).font(.caption.weight(.medium)).lineLimit(1)
                        Spacer()
                        Text(pct(used(r)))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(usageTint(used: used(r) ?? 0))
                    }
                    bar(used(r))
                    scopedCaption(r)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var circular: some View {
        Gauge(value: (worst.flatMap(used) ?? 0) / 100) {
            Image(systemName: "gauge.with.dots.needle.67percent")
        } currentValueLabel: {
            Text("\(Int(entry.style.value(used: worst.flatMap(used) ?? 0).rounded()))")
                .monospacedDigit()
        }
        .gaugeStyle(.accessoryCircular)
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Claude usage").font(.caption2.weight(.semibold))
            if let r = worst {
                Text("\(pct(used(r))) \(windowName) \(entry.style.label.lowercased())").font(.caption.monospacedDigit())
                if let reset = resets(r) {
                    Text(resetText(reset)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    // MARK: bits

    private func bar(_ used: Double?) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary).frame(height: 5)
                Capsule().fill(usageTint(used: used ?? 0))
                    .frame(width: max(4, geo.size.width * (used ?? 0) / 100), height: 5)
            }
        }
        .frame(height: 5)
    }

    private func pct(_ used: Double?) -> String { entry.style.text(used: used) }

    // per-model weekly caps (fable) ride along as a caption whatever "Tracks" is set to
    @ViewBuilder private func scopedCaption(_ r: WidgetPayload.Row) -> some View {
        if let scoped = r.scoped, !scoped.isEmpty {
            HStack(spacing: 8) {
                ForEach(scoped, id: \.model) { s in
                    Text("\(s.model) \(pct(s.used))")
                        .foregroundStyle(usageTint(used: s.used))
                }
            }
            .font(.caption2.monospacedDigit()).lineLimit(1)
        }
    }
}

// MARK: - widget

struct ClaudeUsageWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "ClaudeUsageWidget", provider: Provider()) { entry in
            ClaudeUsageWidgetView(entry: entry)
        }
        .configurationDisplayName("Claude Usage")
        .description("Session or weekly limit, per account — used or left, as set in the app.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

@main
struct ClaudeUsageWidgetBundle: WidgetBundle {
    var body: some Widget { ClaudeUsageWidget() }
}

private extension WidgetPayload {
    // gallery/placeholder sample — never shown once real data lands
    static var preview: WidgetPayload {
        WidgetPayload(rows: [
            .init(id: "1", initial: "A", name: "Alex", planLabel: "Ultra",
                  sessionUsed: 34, sessionResets: Date().addingTimeInterval(3 * 3600),
                  weeklyUsed: 61, weeklyResets: Date().addingTimeInterval(4 * 86400),
                  scoped: [.init(model: "Fable", used: 47, resets: Date().addingTimeInterval(2 * 86400))])
        ])
    }
}
