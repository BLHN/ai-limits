# Changelog

## 1.5.1 - Claude sign-in and honest check errors

- Signing in to Claude from the app opens the browser sign-in (`claude auth login --claudeai`) for the right login folder instead of asking you to type `/login`.
- When `/usage` shows no percentages, the app asks `claude auth status --json` once and tells an expired login ("Sign in to Claude again") from missing data ("No fresh quota data"). Only the signed-in flag and the login type are read.
- Claude Code's first-run setup (theme choice) is recognized: "Finish Claude Code setup" with a Terminal session for it.
- Percentages that Claude Code marks as "last-known usage" are no longer taken as fresh.
- After a restart the last published numbers are reused only when `accounts.json` has not changed since.
- A Claude reset date that names the year ("Jan 1, 2027 at 5am") or has a comma before the time ("Dec 1, 11am") is read correctly.
- A Claude check ends as soon as `/usage` shows fresh numbers: about 3 seconds instead of 17. Claude Code reads the last seven days of its logs while that screen is open, so on a busy profile every check read 8 to 16 GB; now it is up to about 2 GB. Your hooks, plugins and MCP servers are no longer started for a check, and Claude Code is given time to quit by itself.
- Codex: a network or service failure is called "Check failed" instead of "Not logged in", an expired login still asks you to sign in, and an API-key login or a plan without limits has its own note. `--check` prints the error code and HTTP status.
- The setup window writes only what you changed in it: entries of `accounts.json` with mistakes, past the first 8 or edited meanwhile are no longer erased, a file that cannot be read is not replaced, and accounts can be added only after the installed CLIs have been looked up.
- Pace and the forecast are worked out for the moment of the last check. Before, they improved by themselves while checks were failing. With old numbers the Analytics tab shows their age and the reason instead of a forecast.
- `scripts/install.sh` verifies the new build and its copy before it touches the installed app, then swaps the two by renaming. An unsigned build, a full disk or Ctrl+C no longer costs you the working app. `build.sh` keeps the previous build until the new one is signed and verified.
- A CLI installed with nvm is found: if the login shell does not know it, the app asks once more with `.zshrc` read. `--accounts`, `--check` and the other reports look for a CLI the way the app does, not through the `PATH` of your terminal.
- A proxy set in your shell profile (`HTTPS_PROXY` and the like) now reaches `claude` and `codex`. The app asks the shell for these variables once per launch, keeps them in memory and passes them to the two CLIs only.
- A new model version that is not in the price tables yet is counted at the price of the version before it (Opus 5.6 as 5.5 instead of 5.0, gpt-6.2-sol as gpt-6.1-sol instead of "no price") and listed as "Approximate price". The app looks for its own price within a day instead of waiting for the weekly update.
- When one of the two pricing pages fails in the weekly update, that page is tried again the next day instead of a week later, and the date in the tooltip of the total is that of the older page.

## 1.5.0 - login emails, 8 accounts

- Plan and login email under each account name in the popover, the floating panel and the setup window (Claude: `.claude.json`; Codex: `account/read` in the existing app-server session). Kept in memory only, never written, logged or sent; the widget is unchanged.
- "Hide Emails" in the icon menu and on the setup window's Finish step masks emails as `d•••@example.com`.
- Warning when two accounts of the same type are signed into the same login, with a Fix that opens the login Terminal flow for the account with its own login folder (never the default login; the later one when both have their own folders).
- Up to 8 accounts, including several Codex logins with separate `CODEX_HOME` folders (`home` in `accounts.json`, "Add Codex account" in the setup window, `.codex-*` folders suggested).
- The popover and the floating panel scroll inside the visible screen height; denser blocks above 4 accounts. Large widget: one row per account above 4; medium widget: a two-column grid above 4.
- Reorder accounts in the setup window.
- Claude checks stretch their cadence with many accounts (8 accounts: about every 2.5 minutes) so the sequential checks never run back to back.
- `AI_LIMITS_DATA_DIR` moves the app's data folder for isolated test runs, with separate preferences; an invalid value stops the app instead of using the real folder.
- Fixes: a saved account list is no longer lost when it arrives during another reload; a check that finishes after its folder changed is discarded; a `.claude.json` caught mid-write keeps the last plan, email and payment date; the height cap follows the display the popover or panel is on; the medium widget grid marks delayed data; a slow or interrupted `/usage` read counts as a failed check, not "Not signed in"; copied login commands expand `~` in zsh and ignore a `CLAUDE_CONFIG_DIR` / `CODEX_HOME` from the shell profile for default logins; queued Claude cards say they are waiting; at most two Codex app-server checks run at the same time, the rest wait for a free slot.

## 1.4.0 - onboarding

- First-run window that connects Claude and Codex accounts: live checks, one-click fixes in Terminal, extra Claude logins, widget and launch-at-login setup.
- "Fix" links next to failing accounts in the popover and panel.

## 1.3.0 - first public release

- Menu bar app and WidgetKit widget (medium and large) for Claude Code and Codex subscription limits: session, week and per-model weekly windows with reset times, for up to 4 accounts.
- Accounts are detected from the installed CLIs, or listed in `accounts.json` (several Claude logins via `configDir`, explicit CLI paths via `cli`), with live reload.
- Pace line and run-out forecast for every window.
- Next payment date: automatic for Claude, `billing.json` for other accounts.
- Token analytics from local Claude Code and Codex logs for today, 7 and 30 days, per provider and per model, with a cost estimate at public API prices and a 30-day bar chart.
- API prices: built-in table, automatic weekly update from the two public pricing pages, optional `prices.json` overrides.
- Floating panel, launch at login, English and Russian interface.
- Command line: `--self-test`, `--accounts`, `--check`, `--analytics`, `--prices`, `--update-prices`, `--launch-at-login`.
