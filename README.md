# claude usage widget

Tiny native apps that track Claude usage limits across **multiple accounts** at once —
plan, session (5-hour) and weekly (7-day) limits, with how much is left and when each
window resets. A macOS menu-bar app, and an iPhone app with a home/lock-screen widget.

- **menu bar only** — no dock icon (`LSUIElement`), one gauge glyph + optional "% left"
- **multi-account** — sign in to as many Claude accounts as you like; each gets a card
- **google sign-in** — the login window is Claude's real login page, so "continue with
  Google" works exactly as it does in a browser
- **low footprint** — plain SwiftUI + URLSession, polls on an interval you set, no webview
  kept alive after login
- **sessions in your keychain** — nothing is sent anywhere except claude.ai
- **iphone too** — same accounts, same bars, plus a widget for the home and lock screen
<img width="345" height="445" alt="image" src="https://github.com/user-attachments/assets/420206e7-75cd-4a23-8b2f-4f3b93892a88" />

Keep in mind, this is 100% vibe-coded slop, but it works well for me.

## build

needs the Xcode toolchain (Xcode 15+ / macOS 14+). first time only, accept the license:

```bash
sudo xcodebuild -license accept
```

then:

```bash
./build.sh            # -> ClaudeUsage.app
open ClaudeUsage.app
```

or build + drop it into `/Applications` and launch in one shot:

```bash
./build.sh --install  # -> /Applications/ClaudeUsage.app, then opens it
```

> Gotcha: `--install` quits a running copy first (can't overwrite a live bundle), so a
> rebuild-and-reinstall is a single command. config still works alongside it —
> `./build.sh debug --install`.

> Gotcha: the Command Line Tools toolchain alone can't build this — SwiftUI's `@State` /
> `@Observable` macro plugins ship only with full Xcode. `build.sh` uses whatever
> `xcode-select -p` points at.

## iphone

```bash
open ios/ClaudeUsage.xcodeproj   # pick your team + device, ⌘R
```

Same accounts, same usage bars, pull-to-refresh, plus a WidgetKit widget in small, medium,
circular and rectangular families (small and medium also caption the Fable weekly cap
where the account has one). The whole flow — signing, the 7-day free-provisioning
expiry, TestFlight, and turning the widget on — is in **[docs/ios-deploy.md](docs/ios-deploy.md)**.

> TestFlight needs the paid Apple Developer Program ($99/yr). On a free Apple ID you can
> still install straight from Xcode, but the app stops launching after 7 days and the
> widget stays empty — app groups are a paid capability.

## use

1. click the menu-bar gauge → **Add account**
2. sign in (Google, email, whatever) in the window that opens
3. the window closes itself once the session is captured; the account appears as a card
4. repeat for more accounts

each card shows the plan badge, then a bar per limit window:

| window | meaning |
|---|---|
| **Session** | rolling 5-hour limit |
| **Weekly** | 7-day limit across all models |
| **Weekly Fable** | 7-day Fable-only limit (Max and Ultra) — any per-model weekly cap the api reports gets its own bar |
| **Extra usage** | usage credits spent this month vs the monthly cap, plus the prepaid balance — only when the account has credits turned on |

gear icon → refresh interval, toggle the menu-bar percentage, pick what it tracks: session,
weekly, or `Auto` (whichever limit is fullest, per-model caps included). right-click a card
to refresh, re-auth, or remove it.

## how it works

Claude's own apps read usage from claude.ai's web API:

```
GET https://claude.ai/api/organizations/{orgId}/usage
  -> { "five_hour": {"utilization": 12.0, "utilization_precise": 11.8, "resets_at": "…"},
       "seven_day": {…},
       "seven_day_opus": null, "seven_day_sonnet": null, …,
       "limits": [
         {"kind": "session",       "percent": 12, "percent_precise": 11.8, "resets_at": "…"},
         {"kind": "weekly_all",    "percent": 47, …},
         {"kind": "weekly_scoped", "scope_key": "fable",
          "scope": {"model": {"display_name": "Fable"}}, "percent": 47, …} ],
       "extra_usage": {…}, … }
```

`utilization` / `percent` are 0–100 used; the big number flips to "left" (`100 − used`) if
you pick that in settings. session + weekly come from the top-level `five_hour` / `seven_day`;
per-model weekly caps (Fable on Max and Ultra) come only from `weekly_scoped` entries in
`limits`, one bar each, named by `display_name`.

> `seven_day_opus`, `seven_day_sonnet` and the rest of the `seven_day_*` keys come back
> `null` on every plan seen so far — reading per-model caps from them shows nothing.

> the payload also carries a pile of codenamed keys (`tangelo`, `maple_sundial`, …), mostly
> `null`. they're ignored — no telling what they mean or how long they'll last.

the same payload carries `extra_usage` (`used_credits`, `monthly_limit`, `utilization`,
`currency`, `decimal_places`) — usage credits spent this month against the cap, in cents.
the remaining balance comes from a second call:

```
GET https://claude.ai/api/organizations/{orgId}/prepaid/credits
  -> { "amount": 4250, "currency": "USD", … }   # cents
```

> `prepaid/credits` needs `billing:credit:get`, which team/enterprise seats don't have — the
> row then shows spend vs cap without a balance. the monthly reset date is inferred (1st of
> the month, UTC); the api doesn't report it.

auth is the
browser session cookie captured at login (`sessionKey` + Cloudflare's `cf_clearance`),
replayed with a matching user-agent. identity + plan come from `/api/bootstrap` and
`/api/organizations`.

> Gotcha: this is Claude's **internal** web API, not a published one — Anthropic can change
> the shape or the fields at any time. the decoders are written to tolerate missing/renamed
> windows, but a big change could still need a code bump. if a card shows "session expired",
> just re-add the account.

## layout

`ClaudeUsageKit` is the cross-platform core; each app is just its own UI on top. It's a
separate package so the iOS project can link it without ever seeing the AppKit executable.

```
ClaudeUsageKit/Sources/ClaudeUsageKit/    shared by both apps
  ClaudeAPI.swift      claude.ai web-api client (identity, orgs, usage)
  Keychain.swift       account list + sessions, optional shared access group
  Models.swift         Account, UsageWindow, Plan, snapshots, bar colours
  SharedStore.swift    app-group handoff to the widget + AppConfig

Sources/ClaudeUsage/        macOS menu-bar app
  App.swift            @main, MenuBarExtra, the menu-bar label
  Store.swift          @Observable state: accounts, polling, add/remove
  LoginController.swift  WKWebView login → captures the session cookies
  PanelView.swift      dropdown UI: cards + usage bars
  SettingsView.swift   inline settings tray

ios/                        iPhone app + widget
  App/                 @main, account list, cards, WKWebView login sheet
  Widget/              WidgetKit timeline + the four families
  Config/              Info.plists and entitlements for both targets
  archive.sh           archive → .ipa → App Store Connect
```

> Gotcha: `ios/App` and `ios/Widget` are Xcode 16+ *synchronized* folder groups — new
> `.swift` files there are picked up from disk, so the `.xcodeproj` never needs editing to
> add a file.
