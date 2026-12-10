# Changelog

## Unreleased

- Added a single four-slot menu rail with Liquid Glass on macOS 26. All stays in the first slot, and positional shortcuts select the pinned views. The separate Inbox button opens Mentions.
- Added drag-and-drop pinning and reordering in Settings → Views, with Labels and Milestone templates and a prompt for unsaved edits.
- Added Saved Views for All, My PRs, Reviews, Mentions, Blocked, Ready to Merge, CI Failing, Unassigned, and Drafts. Tabs show rule-specific icons and counts when the app has enough evidence, and PR rows display rule blockers without repeating native conflict or CI indicators.
- Linked the status-item badge to Saved Views counts. New custom and imported views start with notifications off.
- Added Saved Views commands to `ghpr` and local MCP tools for listing and querying views, inspecting milestone progress and blockers, and rendering an on-demand digest.
