# ClaudeUsage — development

For users: see the [README](../README.md).

## Building from source

Requirements: macOS 11 or later and **Xcode** (not just the command line tools: the tests need XCTest).

```bash
./scripts/build-swift.sh            # Swift tests + universal build + Developer ID signature (hardened runtime)
                                    # → dist-swift/ClaudeUsage Dev.app (bundle id …claude-usage.dev)
./scripts/build-swift.sh --release  # same, as the real bundle → dist-swift/ClaudeUsage.app
./scripts/beta.sh                   # dev build next to the installed app, restart it, verify a fresh fetch
./scripts/deploy.sh                 # release build to /Applications (only at a release tag; --force otherwise)
./scripts/make-dmg.sh               # release build + notarized ClaudeUsage.dmg (+ .sig if the signing key is present)
(cd swift && swift test)            # tests only
```

`beta.sh` and `deploy.sh` end with `✓ fetch verified` or fails with the last log lines. `CFBundleVersion` is the build time (`YYYYMMDD.HHMMSS`), so you can see which build is running.

The **dev build** runs next to the installed app for side-by-side testing: it has its own bundle id, a `β` before the menu bar title and notification titles, and its own files (`~/.claude/*.dev.json`, `~/.claude/usage-history-dev/`, `~/Library/Logs/ClaudeUsage-Dev.log`).

**Layout:**

- `swift/Sources/UsageCore` — pure logic (Foundation only), tested with XCTest.
- `swift/Sources/ClaudeUsage` — the AppKit glue: menu bar, popover, fetch, notifications, updater.
- `dev/dashboard.html` — the popover UI (a WKWebView).
- `swift/Resources/strings.json` — all user-facing text, Dutch and English. Every new key goes in both languages.
- `swift/Resources/fetch.js` — the fetch script for the webview fallback; `UsageCore/NativeFetch.swift` mirrors it, so change them together.
- `swift/Tests/UsageCoreTests/Fixtures/core.json` — frozen expected outputs from the former Python app (1.x, removed in 2.2; see git history). The Swift code must keep reproducing them.

**Test hooks:** `ClaudeUsage --render-status-image <pct> <out.png>`, `--render-menubar-ring <pct> <light|dark> <out.png>`, `--verify-release <file> <file.sig>`, `--sign-release <file>`, `--probe-native-fetch` (HTTP statuses and response key paths, no values), and for the dev build `--test-notification` and `--update-feed <url>` (e.g. a local `file://…/release.json`, to test the updater end to end).

**UI without the app:** `python3 -m http.server 8765` in the repo, open `dev/dashboard.html`, and call `updateData({...})` with sample data (360×296, light and dark).

## Making a release

1. Bump `VERSION` in `scripts/build-swift.sh`. Commit and push.
2. `./scripts/make-dmg.sh` creates `ClaudeUsage.dmg`, signs it with Developer ID, notarizes it (`notarytool`, keychain profile `menubar-apps-notary`), staples the ticket and checks Gatekeeper; then `ClaudeUsage.dmg.sig` (signed with `ClaudeUsage --sign-release`, then verified; after stapling, because stapling changes the DMG).
3. Create a GitHub release with tag `vX.Y` and **both** files attached. Without the `.sig`, the in-app updater rejects the release.

**Code signing and notarization:** needs a *Developer ID Application* certificate in the login keychain and a notary profile (`xcrun notarytool store-credentials menubar-apps-notary --apple-id … --team-id …`). Override with `SIGN_IDENTITY` and `NOTARY_PROFILE`. The dev build gets the same hardened runtime (without a timestamp), so a hardened-runtime problem shows up in the β first; without the certificate it falls back to ad-hoc (`SIGN_IDENTITY=-` forces that). A release build without the certificate fails.

**Start at login:** the app arranges it once on its first launch from `/Applications` (`LoginItem.swift`): `SMAppService.mainApp` on macOS 13+, the LaunchAgent `com.jos.claude-usage` on 11–12. Installs from before 3.5 keep their LaunchAgent (no second start). Turned off in System Settings, it stays off. `install.sh` is no longer in the DMG.

The signing key lives in `~/.config/claude-usage/release-signing-key.pem` (Ed25519, PKCS#8 PEM) and never goes into git. Back it up: without it you cannot ship updates that existing installs accept. `--sign-release` refuses a key that doesn't match `updatePublicKeyHex`, so a wrong key can't slip into a release.

Forking? Change `updateAPIURL` and `updatePublicKeyHex` in `swift/Sources/UsageCore/Update.swift` and make your own key:

```bash
openssl genpkey -algorithm ed25519 -out ~/.config/claude-usage/release-signing-key.pem
openssl pkey -in ~/.config/claude-usage/release-signing-key.pem -pubout -outform DER | tail -c 32 | xxd -p -c 32
```

The second command prints the public key for `updatePublicKeyHex`. A new key in an existing app means every user has to update once by hand.

## UI and design system

The popover is `dev/dashboard.html`. Its look is defined by the [Usage Meter design system](https://claude.ai/artifact/YXYFx4aQeGdwM7nHP78vCa) (private Claude Design artifact), implemented as design tokens in the `:root` block at the top of that file and documented in [DESIGN.md](DESIGN.md). Work from the design system; when the UI needs something it doesn't have, update the design system in the same PR (see [Design system first](DESIGN.md#design-system-first)). Also: use tokens only, keep text contrast at WCAG 2.2 AA in light and dark, and put all user text in `swift/Resources/strings.json` (Dutch and English).

## Logs and pitfalls

- Log: `~/Library/Logs/ClaudeUsage.log`; fetched data: one file per source in `~/.claude/usage-limits/` (`claude-desktop.json`, `claude-code.json`, `codex.json`, `cursor.json`; up to 2.1 this was `~/.claude/usage-limits.json`, moved on first launch).
- Usage history (own storage; the API keeps none): `~/.claude/usage-history/YYYY-MM.jsonl`, one line per fetch with raw API values only, about 5.5 MB per month. Stays local.
- **Source ≠ running:** changes only take effect after `./scripts/beta.sh` (dev build) or a release. The installed app runs what users have; work in progress goes to the dev build.
- **Universal builds, macOS 11+:** releases ship arm64 + x86_64. An update is one-way: an arm64-only release would leave Intel Macs with an app that doesn't start.
- **Keychain:** the cookie password is read with `/usr/bin/security`, once per launch. Don't switch to `SecItemCopyMatching` without a plan: every user would get a new Keychain prompt.
- **Claude Code:** its OAuth token (Keychain item `Claude Code-credentials`, also via `/usr/bin/security`) is read only when the one in memory has expired, and never refreshed: refreshing rotates Claude Code's own refresh token and logs it out. Usage comes from `api.anthropic.com/api/oauth/usage`; after a 429 the app waits at least 5 minutes.
- **Claude Code's account:** `oauthAccount` in `~/.claude.json` can name another organization than the token in use, so the token's profile (`api.anthropic.com/api/oauth/profile`) decides. The token is read once per launch (and again when it expires or `~/.claude.json` changes); its organization is kept in memory only, tied to that token: an expired or re-read *same* token keeps it, another token without a profile answer drops it and `~/.claude.json` counts again. At launch a "same account as the desktop app" verdict waits for the desktop app's first fetch of this run (its file on disk is the previous run's).
- **Why that Keychain read doesn't prompt:** Claude Code itself writes `Claude Code-credentials` with `/usr/bin/security`, so the item's ACL trusts exactly `/usr/bin/security` (partition `apple-tool:`). Reading it with that same tool matches the ACL: no prompt, for any account, also after Claude Code refreshes the token (an update keeps the ACL). A read through `SecItemCopyMatching` from the app would not match and would prompt. Only a locked login keychain asks for a password.
- **Cursor:** its access token is read from a copy of Cursor's state database (`~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`, `cursorAuth/*`), only when the one in memory has expired, and never refreshed. Usage comes from `api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage`, the endpoint Cursor's own usage view uses. It is not an official API and may change without notice. Cursor reports one monthly window (`WindowKind.monthly`); there are no notifications or history for it.
- **Same identity across versions:** bundle id `com.jos.claude-usage`, executable `ClaudeUsage`, LaunchAgent `com.jos.claude-usage` and the files in `~/.claude/` must stay the same, or updates break existing installs.
