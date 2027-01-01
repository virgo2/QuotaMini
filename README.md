<img src="assets/AppIcon-1024.png" width="112" height="112" alt="QuotaMini icon">

# QuotaMini

**English** · [한국어](README.ko.md)

A tiny macOS menu bar app that shows how much of your **5-hour usage window** is left for
**Codex**, **Claude Code**, and **Antigravity** — all in a single menu bar item.

<img src="docs/screenshots/menubar-light.png" height="28" alt="Menu bar (light)"> &nbsp;
<img src="docs/screenshots/menubar-dark.png" height="28" alt="Menu bar (dark)"> &nbsp;
<img src="docs/screenshots/menubar-mini-light.png" height="28" alt="Menu bar Mini mode (light)"> &nbsp;
<img src="docs/screenshots/menubar-mini-dark.png" height="28" alt="Menu bar Mini mode (dark)">

<img src="docs/screenshots/popover-light.png" width="300" alt="Popover (light)"> &nbsp;
<img src="docs/screenshots/popover-dark.png" width="300" alt="Popover (dark)">

## Features
- One compact menu bar item with each service's logo and remaining percentage.
  `?` means you need to sign in again, `-` means the lookup failed, and `…` means it is still loading.
- Switch between **Standard** (horizontal logos + `%`) and **Mini** (clean color-coded dots stacked in 1–3 rows, automatically scaling to fit the number of enabled agents in ~24pt width) right from **Menu Bar** in the popover — ideal for MacBooks with a notch.
- Click it to see how long until each window resets. If a sign-in has expired, **Sign In Again**
  runs that CLI's own login command in the background so the sign-in page opens directly in your
  browser, then refreshes that service automatically once login finishes. If the CLI exits quickly
  with an error, QuotaMini falls back to Terminal automatically; while waiting, the popover offers
  **Open in Terminal** and **Cancel**, and if browser sign-in does not finish, it offers **Sign In
  Again** and **Open in Terminal**. Logins completed in Terminal are picked up on the next
  scheduled or manual refresh.
- Switch between **Left** and **Used** in the popover to show the remaining or used percentage in
  both the popover and the menu bar. The default is **Left**.
- The popover also has **Agents to Show** toggles, per-service **Auto Refresh** intervals
  (1, 2, or 5 minutes; default 2m for Codex and Antigravity, 5m for Claude), **Launch at Login**,
  **Refresh Now**, **Quit**, and the app version.
- Hide the services you don't use. Hidden services are never queried.
- Refreshes shortly after your Mac wakes from sleep. After detecting a network reconnection, QuotaMini schedules a retry for failed lookups that aren't rate-limited. No Dock icon.
- English and Korean, following your system language.
- Light and dark app icons.
- Built with Swift and Apple frameworks, with no third-party dependencies.

## Requirements
- macOS 14 Sonoma or later (Universal: Apple Silicon and Intel).
- At least one of these CLIs, installed and signed in:
  [Codex CLI](https://github.com/openai/codex) (`codex`),
  [Claude Code](https://docs.anthropic.com/en/docs/claude-code) (`claude`),
  Antigravity CLI (`agy` 1.5.22 or later).

## Install
With [Homebrew](https://brew.sh):
```sh
brew install --cask virgo2/tap/quotamini
```
Or download `QuotaMini-<version>-universal.zip` from
[Releases](https://github.com/virgo2/QuotaMini/releases), unzip it, and move `QuotaMini.app`
to `/Applications`. The app is signed with a Developer ID and notarized by Apple.

On first launch, macOS may ask for permission to read the `Claude Code-credentials` keychain
item. The prompt may name `security`, the system tool QuotaMini uses to read it. Choose
**Always Allow** so you aren't asked again, or **Deny** and hide Claude.

## How it works and privacy
QuotaMini only **reads** the sign-in data that each CLI already stores. The app never modifies
tokens itself, and it sends each token only to that provider's own usage endpoint. When a sign-in
has fully expired, QuotaMini shows `?` and offers to run that CLI's login command for you.

Claude's access token lasts only about 8 hours. When it has expired but the refresh token is still
valid, QuotaMini runs `claude plugin list` so that Claude Code refreshes the token itself. If
`claude plugin list` exits with a nonzero status, QuotaMini tries `claude auth status --json` once.
It does this only when Anthropic's server is reachable and `claude --version` confirms Claude Code
is 2.1.317 or later (older versions could sign you out during a slow refresh). In rare cases, such
as a very slow sign-in server, Claude Code may exit before saving the new token, and you may need
to sign in again.

| Service | Sign-in data (read only) | Request |
|---|---|---|
| Codex | `~/.codex/auth.json` (`CODEX_HOME` if set; file credential storage) | `GET https://chatgpt.com/backend-api/wham/usage` |
| Claude | Default Keychain item `Claude Code-credentials`, else `~/.claude/.credentials.json` (custom `CLAUDE_CONFIG_DIR` is not used) | `GET https://api.anthropic.com/api/oauth/usage` |
| Antigravity | handled by `agy` itself | runs `agy usage --json` (Gemini 5-hour window) |

- QuotaMini itself contacts only the two endpoints above, using an ephemeral session (no cookies
  or cache). The only exceptions are two connection checks, both sent without a token: one to
  `https://api.anthropic.com/` before asking Claude Code to refresh, and one to
  `https://oauth2.googleapis.com/` when `agy` asks you to sign in, because `agy` can also do that
  when your Mac is merely offline. Token refreshes are handled by `claude`, and Antigravity's
  network traffic by `agy`.
- QuotaMini has no analytics or telemetry and runs no servers of its own.
- Tokens and response bodies are never written to logs or shown in error messages (HTTP status
  codes only).
- Settings live in `~/Library/Preferences/com.eungillee.QuotaMini.plist`.

> **Unofficial endpoints & `-` (rate limits).** The Codex and Claude usage endpoints are not
> public APIs. They are the same ones the official apps use, and they may change or rate-limit
> (`HTTP 429`) without notice — especially Claude's `/api/oauth/usage`. After a `429`, QuotaMini
> slows automatic checks for that service only (5 → 10 → 15 minutes). During a `429` or another
> transient error such as a network failure, it keeps showing the last valid percentage for up to
> 20 minutes after the last successful check (or until the 5-hour window resets, if sooner), then
> shows `-`. If you see `-` often, set that service's interval to `5` minutes (Claude's default).
> Clicking **Refresh Now** repeatedly while rate-limited can make the limit last longer, so wait
> about 5 minutes instead. Antigravity uses its documented `agy usage --json` command.

## Tip: MacBooks with a notch
Switch **Menu Bar** to **Mini** in the popover to stack all three services into ~25pt width (smaller than a single standard service slot). Hiding the services you don't use also makes QuotaMini narrower.

If the rest of the menu bar is still crowded, you can tighten the spacing between all menu bar items, then log out and back in:
```sh
defaults -currentHost write -globalDomain NSStatusItemSpacing -int 8
defaults -currentHost write -globalDomain NSStatusItemSelectionPadding -int 8
```
To undo, delete both keys, then log out and back in:
```sh
defaults -currentHost delete -globalDomain NSStatusItemSpacing
defaults -currentHost delete -globalDomain NSStatusItemSelectionPadding
```

## Build from source
```sh
swift build && swift test        # build and run the tests
scripts/build-app.sh             # dist/QuotaMini.app (needs a Developer ID certificate)
scripts/build-app.sh --notarize  # also notarize and make the release zip
scripts/make-icon.sh             # regenerate the app icon from assets/icon/*.svg
```
`.build/debug/quota-probe` prints a live lookup in the terminal (tokens are never printed).

## License
[MIT](LICENSE). The service logos come from [CodexBar](https://github.com/steipete/CodexBar)
(MIT) and remain trademarks of their owners; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
QuotaMini is not affiliated with OpenAI, Anthropic, or Google.
