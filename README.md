# PR Dashboard

A Mac menu bar app for the GitHub pull requests that involve you.

Open the icon next to the clock. You see PRs you opened, PRs waiting on your review, and PRs that mention you, without keeping a GitHub tab open. Leave it running and it sends at most one short reminder when a review, a comment, or a failing check actually needs you.

It does not replace GitHub, and it is not a bot on GitHub's servers. You still review, comment, and merge there. This app reads and reminds. It changes GitHub only when you click.

The app is **PR Dashboard**. This repository is [`kong/ghpr-view`](https://github.com/kong/ghpr-view). The local command is `ghpr`.

![macOS](https://img.shields.io/badge/macOS-13.0+-blue)
![Swift](https://img.shields.io/badge/Swift-5.0-orange)

![Menu bar list of your pull requests](assets/menu-bar.png)

## Highlights

**Your PRs, next to the clock.** Authored PRs, review requests, and mentions in one popover. CI and unresolved comments show on the row.

**A reminder only when it matters.** The first look at a PR is silent, so an old backlog is not replayed as news. After that, at most one digest every 30 minutes, and only when something new needs you. It can go to a Mac notification, a Slack DM to yourself, or both. Activity says why each item concerns you. Dismiss, snooze, and mute affect the reminder only. The app does not review, comment, or rerun CI for you, and it only watches while this Mac is awake and the app is running.

![A digest notification](assets/digest.png)

![Activity window](assets/activity.png)

**It stays on this Mac.** There is no account on our side. If you want the same list somewhere else, a userscript can add a small ghpr menu on a GitHub PR page, and the local `ghpr` command can answer a coding agent. Neither one submits a review to GitHub.

## Saved Views

The menu has one row of up to four tabs. **All** always occupies the first slot. Pin up to three other views and use `⌘1`–`⌘4` to select them by position. A pinned view that cannot be resolved keeps its slot, so the shortcuts can skip a number until you replace or remove it. On macOS 26, the tab rail uses Liquid Glass. Inbox opens Mentions from a separate button.

Open **Settings → Views** to arrange the rail. Drag from the Built-in or Custom pool to pin a view. Drag between slots to reorder, or out of the rail to unpin. A new view inserted into a rail with room shifts the other pins. When all three slots are occupied, dropping a new view on a slot replaces that pin. Dragging a Labels or Milestone template opens an editor. Labels takes one exact label and Milestone takes a repository and milestone. Press **Save** to apply your edits. If you leave or close Settings with edits pending, it asks what to do with them.

My PRs and Reviews start pinned on a fresh setup. A tab can show a count with a small icon for its rule when the app has enough evidence. Click the number to filter to the matching PRs and click it again to clear that filter. **All** shows its total without a number filter. PR rows show rule blockers alongside existing review and CI information.

| View | Membership and count |
| --- | --- |
| All | Open PRs tracked by the app, counted once per PR. |
| My PRs (Authored) | PRs you opened. The number counts open PRs with unread unresolved threads. |
| Reviews (Review Requested) | PRs that requested your review. The number counts open PRs waiting for your attention. |
| Mentions | PRs the app collected from mentions and direct mentions. |
| Blocked | Tracked open PRs that the view's rules assess as blocked. |
| Ready to Merge | Tracked open PRs assessed as ready to merge. The number counts all Ready PRs. Clicking it shows the Ready PRs idle for more than 24 hours. |
| CI Failing | Tracked open PRs with CI failures that the view's rules treat as blocking. |
| Unassigned | Tracked open PRs overdue for a first human review under the view's rules. |
| Drafts | Tracked open drafts. The number counts drafts past the configured inactivity threshold. |

The status-item badge reflects the Saved Views badge policy. New custom and imported views start with notifications off.

### CLI and MCP

With PR Dashboard running, the CLI reads the app over its local socket.

```sh
ghpr views list --json
ghpr view builtin-blocked --format json --limit 20
ghpr milestone <view-id> --format md
ghpr digest builtin-authored --template release
```

`ghpr view` accepts filters and grouping. `ghpr milestone` shows collected progress and risks. `ghpr digest` renders Markdown on demand. `ghpr query` accepts a GitHub search expression. Availability depends on what the running app supports and has collected.

The local `mcp-ghpr` server offers `list_views`, `query_view`, `get_milestone_status`, `get_pr_blockers`, `get_digest`, and `search_prs`. Use the IDs from `list_views` when querying a view. Query results may report incomplete sources or unavailable data. Treat those states separately from a collected empty result. Custom search and milestone membership is not yet populated by the live Saved Views provider, so these views can report unavailable rows and counts even when milestone counters are available.

## Install

```bash
brew install xiaocang/tap/prdashboard
```

Or download the latest [release](https://github.com/kong/ghpr-view/releases), unzip it, and move `PRDashboard.app` to Applications. The first open may need a right-click → Open.

No Dock icon, unless you open Activity or Settings.

## Sign in

Click the menu bar icon, then **Sign in with GitHub**, and enter the code at [github.com/login/device](https://github.com/login/device).

If that is blocked, use a [personal access token](https://github.com/settings/tokens) with `repo`, `read:user`, `workflow`, and `read:org`. A release build keeps it in the Keychain.

## Requirements

macOS 13 or later, and a GitHub account. The interface is in English and Simplified Chinese.

## Build from source

Building the native app requires Xcode 26 or later with the macOS 26 SDK or later. The app still runs on macOS 13 and later; older systems use standard bordered controls.

```bash
git clone https://github.com/kong/ghpr-view.git
cd ghpr-view
scripts/run.sh
```

`make build-cli` builds `ghpr`. `make install-mcp` is optional and needs Node.js.

Native UI tests use the isolated `UITesting` app and require an unlocked macOS desktop:

```bash
xcodebuild -project PRDashboard.xcodeproj -scheme PRDashboard -configuration UITesting \
  -destination 'platform=macOS,arch=arm64' -only-testing:PRDashboardUITests test
```

Auxiliary-window tests select windows through the native Window menu and click the shared controls. Content dimensions are checked by the fixture's AppKit smoke capture; transparent accessibility measurement elements can intercept hit testing and must not cover those controls.

## Security

Credential storage, the local socket, and the browser bridge are described in [SECURITY.md](SECURITY.md). Report a vulnerability there, not in a public issue.

## License

Apache License 2.0. See [LICENSE](LICENSE).

## Contributing

Issues and pull requests are welcome at [`kong/ghpr-view`](https://github.com/kong/ghpr-view/issues).
