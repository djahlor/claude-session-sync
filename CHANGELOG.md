# Changelog

All notable changes to Claude Session Sync, newest first. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the version numbers follow [Semantic Versioning](https://semver.org/).

To update, paste the install sentence from the [README](README.md#install) into Claude Code again, or run its Terminal command. Check your version with `claude-session-sync --version`.

## [Unreleased]

### Fixed

- Moving between workspaces of the same account (such as from a Team workspace to a personal plan) after the 45-second post-switch window, or after a chat-enrollment restart, now syncs automatically for every account. The helper watches Claude's Local Storage timestamp while Claude runs and runs a single-shot `workspace-after-switch --once` check after changes (debounced and rate-limited), restarting once per new workspace scope with a durable `workspace_hash` guard so it never loops. A manual quit or `restart-claude` after moving workspaces within the same account also copies the groups instead of skipping with `account-changed-without-switch-restart`, while still preserving pending edits in the active workspace.
- The first switch into an account whose chat folder came over from another Mac opened with only the old chats in that folder. Such a folder joined sync only after Claude saved a chat there, so the rest arrived after a first chat and one more quit. The folder of the account and workspace Claude shows now joins when that account logged in on this Mac, with no chat needed. The check after a switch also restarts Claude once more when the account's folder is still outside sync, so the first switch ends with every chat. This changes one earlier rule: a folder with chats from before the login used to stay out until Claude saved a new chat there. Folders of accounts that never logged in on this Mac stay out, as before, and a chat deleted in the synced accounts stays deleted when a joining folder still holds it.
- A switch into an account with more than one workspace left the new account without groups. Claude opens one workspace at the sign-in and can move to another seconds later, by itself or by a click, and the switch had copied the groups into the first. The helper now checks once after every switch, for about 45 seconds, whether Claude moved to another workspace of that account that shows other groups. Only then it restarts Claude once more and copies the groups there. A check that cannot tell keeps Claude open, and no switch gets more than this one extra restart. A copy still waiting to upload for the first workspace no longer blocks the copy for the second. When the workspace Claude moved to already shows the same groups, Claude stays open and that workspace becomes the source for the next switch, so groups you change there travel with you.
- New accounts whose empty session folder is created within five seconds of login now join sync and receive existing chats. Folder creation is compared with the login time; the five-second delay still applies to chat writes, and a folder with chats from before the login does not join this way.

## [0.9.1] - 2026-11-04

### Added

- Install with Homebrew: `brew install djahlor/tap/claude-session-sync`, then `claude-session-sync install`. The second line runs the same installer, with the same questions and options, as the Terminal command. With Homebrew, every command also works as plain `claude-session-sync`, for example `claude-session-sync status`. The tap follows the newest release by itself.
- A **Download for Mac** button in the README. It gets `Claude-Session-Sync.zip` from the newest release, instead of a ZIP of the whole main branch.
- Each new version is now published as a GitHub release, with its notes from this changelog and the ZIP attached. The Terminal command already installs the newest release, so it now gets each version as soon as it is merged.

### Changed

- The README starts with one plain line, an "Is it safe?" section with who made it, and a "Remove it" section. The install section lists, in order: ask Claude to install it, download for Mac, and Terminal with one command or Homebrew, folded.

## [0.9.0] - 2026-11-04

### Added

- Install from Claude Code. Paste one sentence into a Claude Code chat: "Install Claude Session Sync from github.com/djahlor/claude-session-sync. Follow its INSTALL.md, and tell me what it does before you run anything." Claude follows the new [INSTALL.md](INSTALL.md): it downloads the code to a temporary folder, reads `install.sh`, checks the code for network calls, says what it adds and where, asks the two install questions in chat, installs after a yes, and checks the version, the status and the login item. It never quits Claude. A second sentence removes it. The README now leads with this route, with a table of every file it puts on the Mac.
- `--no-stop-artifact-warnings` and a remembered `--no-share-skill` for `install.sh` and `get.sh`. A no given in a chat is saved the way Enter or `n` is at the Terminal questions, so a later update from Terminal does not ask again. Neither undoes an earlier yes.

### Changed

- `uninstall --apply` also takes the artifact warning switch out of `~/.claude/settings.json` when a sync put it there. Before, you had to turn the option off and let Claude close once before uninstalling. A switch you put in yourself stays.

## [0.8.1] - 2026-11-04

### Fixed

- A switch copied no chats when Claude quit to install an update at the sign-in. The sync at sign-out saw the new account in Claude's config and stopped before its first write, though Claude was closed and no folder was in use. It then recorded the run as committed with 0 of 37 changes written. On 04-11-2026 the next account opened without 42 of its chats, and 145 more missed their newest messages. A sign-in now stops the writes only while a Claude runs. The check comes before any copy is staged, once more after the last write, and a run it stops reports `interrupted`, never `committed`. A slow process check no longer runs before every write.
- The restart for that switch found Claude closed and did nothing, and the sync queued after the quit was dropped. It now runs the switch's sync anyway, as part of the restart: a Claude that opens meanwhile, as the updater did two minutes later, is asked to quit, and Claude opens when the sync is done. The helper also looks for such a Claude every second, as the notice that an app opened can be missed. A quit during the groups check after a sign-in takes the same restart, instead of a sync that left Claude closed. A switch that still stops because Claude opened restarts again, up to twice.
- The sync at sign-out kept running for about 10 minutes after the sign-in, scanning 10.9 GB of chat transcripts for sent pictures, and the restart for the switch waited for it. The picture scan at sign-out now runs last, only while Claude is still signed out and after the chats synced, and stops at a sign-in or after 30 seconds, also while it reads the chat records. The scan after a switch now runs once Claude has reopened. Every scan saves how far it read when it stops or fails, a transcript that cannot be opened, or was deleted during the scan, no longer holds up the others, and a stopped scan goes on at the next sync.
- Routines were skipped as unsafe on a busy Mac, and the switch reported a failed restart. The check for a running Claude gave `ps` 2 seconds and one retry within 5 seconds in all; it took longer. Every such check now has 15 seconds. The menu-bar helper stopped its restart check after 10 seconds and then dropped the restart; it now waits 25 seconds, tries again every 30 seconds while the Mac is busy, up to 10 tries, keeps that count when the restart waits for a running sync, and runs a sync that waited meanwhile.
- A switch whose sync partly failed showed only `restart-failed`. The status now says `sync-incomplete` when Claude reopened, with `steps`: each part that did not finish and why, as the sync tool lists it.

## [0.8.0] - 2026-11-03

### Added

- The install asks once whether to stop the red "Artifact comment monitor ... didn't resume" warnings, and says the cost: Claude stops answering comments on artifact pages by itself. Enter means no. The answer is saved in the config, so an update never asks again; agents and scripts pass `--stop-artifact-warnings` instead.
- The share-artifacts skill for Claude Code. An artifact page belongs to the account that published it and looks deleted on the others. Ask Claude "share this page with my other accounts": it finds the page, asks whether the other accounts should read it or also edit it, gives the Share clicks with the emails to paste, and checks the result. The install offers to add it, and each update keeps it current. Sync does not share pages itself, because that would mean reading Claude's sign-in and scripting claude.ai, which Anthropic's terms forbid; evidence in [docs/artifact-sharing-findings.md](docs/artifact-sharing-findings.md).
- `get.sh` passes options after a dash to the installer, for an install with no questions: `zsh -c "$(curl -fsSL .../get.sh)" - --stop-artifact-warnings --share-skill`.

### Changed

- The status window can be closed: it has a close button, a click on it closes it, and it closes by itself after 8 seconds instead of 10. **Show the status window** in the **Sync** menu turns it off for good. It no longer opens at every login or update, only when Claude quits or reopens by itself or sync needs attention.

### Fixed

- The README, the technical reference and the 0.6.8 notes said Anthropic does not document `CLAUDE_CODE_ARTIFACT_COMMENTS_AUTOREACT`. It is listed in the [Claude Code environment variables](https://code.claude.com/docs/en/env-vars), from Claude Code 2.1.228.

## [0.7.1] - 2026-11-03

### Added

- A switch to an account that already has the same groups no longer restarts Claude. When groups are the only thing left that needs Claude closed, the background helper waits up to 20 seconds after the sign-in for Claude to load the new account's groups from Anthropic's servers, then compares them with the main account's. The same groups keep Claude open, and the new account becomes the main one. Different groups, a sign-in Claude has not settled in time, or anything unclear restart Claude once, as before. It reads only a copy of Claude's database. With browser logins on, every switch still restarts once.

## [0.7.0] - 2026-11-03

### Added

- A switch can go without a restart. Claude reads the next account's chats and routines from disk when that account signs in, so the background helper now syncs them the moment you sign out, while you sign in to the other account. The account just left is never written then, because Claude still saves its chats until the next sign-in; its copies follow at the next quit. Claude restarts only when something still needs it closed: groups, browser logins, or a sign-in that came before the sync finished. On by default; `sync_while_signed_out: false` in the config turns it off. Findings and evidence: [docs/live-sync-findings.md](docs/live-sync-findings.md).

### Changed

- The archive pass reuses the chat planner's file list instead of listing every chat file again. A sync with nothing to do took 9 to 14 seconds instead of 15 to 21 on a copy of 46,000 chat files.

## [0.6.9] - 2026-11-03

### Fixed

- Routine sync stopped for good after Claude opened during a switch. Claude opened while the sync wrote routines, so the write stopped, and its rollback stopped too, since nothing is written while Claude runs. Claude then saved run times and new routines into manifests the run had not reached, and every later sync ended with `recovery requires attention: recovery found independently changed data`: 6 of 24 files written on 01-11-2026, no routine sync since. The next sync with Claude closed now puts back only the old comparison snapshot, keeps every manifest as it is, and merges again, so the cut run finishes and Claude's own changes stay. A snapshot that changed outside the tool still needs attention.

## [0.6.8] - 2026-11-03

### Added

- `stop_artifact_warnings` in the config, to stop the red "Artifact comment monitor ... didn't resume" warnings. Each artifact page Claude publishes turns on automatic replies to its comments and saves a note in the chat's history. Reopening the chat restarts every saved note, and after an account switch a page owned by another account fails each time: 2,501 notes in 165 chats on 29-10-2026. With `configure --stop-artifact-warnings --apply`, each sync with Claude closed adds `"CLAUDE_CODE_ARTIFACT_COMMENTS_AUTOREACT": "0"` to the `env` block of `~/.claude/settings.json`, so new chats save no notes, and removes the saved notes from closed chats after a backup. A chat whose Claude Code process still runs is skipped. Turned off, the next sync takes the key out only if sync put it in. The cost: Claude no longer answers artifact comments by itself in the background. The switch is listed in Anthropic's [Claude Code environment variables](https://code.claude.com/docs/en/env-vars), from Claude Code 2.1.228. `status` shows `artifact_warnings` and `artifact_warnings_cleared`. Off by default.

## [0.6.7] - 2026-10-29

### Fixed

- Routines ran in manual after a switch. Claude marks a mode it copied from the chat that made a routine, and while a server flag is on, or before the flags load right after Claude starts, a marked mode runs in manual. The mark stayed on the account that made the routine: after choosing the mode on another account and switching back, the routine still ran in manual there. The mark now travels with the mode, and a copy that holds the same mode without it clears it everywhere. 15 routines held a mark on one account on 29-10-2026.

### Added

- `routine_mode_when_unset` in the config. A routine made by a chat can be saved with no mode, and then every run starts in manual on every account: 8 of 25 routines on 29-10-2026. With this set, the sync saves that mode on each routine no copy gives a mode. A mode chosen on the routine's page, manual included, never changes. Off by default.

## [0.6.6] - 2026-10-22

### Fixed

- A chat archived under one account showed again in Recents after a switch. Claude archives without moving the chat's activity time, so the copies tied, and the tie-break needs one copy that holds everything. When the archived copy was behind on a title, pull request or published page, the archive never spread: 24 chats on 22-10-2026. The archive state now syncs on its own, before the chats: the newest archive or unarchive wins, and using a chat counts as opening it. Only the archive fields change, through the journaled engine. On by default; `sync_archive_state: false` in the config turns it off.

### Changed

- The one-line installer installs the newest release, or `main` while the repository has none. The release lookup gives up after 10 seconds.
- An unexpected error now prints a traceback to report. Errors the tool raises on purpose, and damaged database files, still print one line.
- Code cleanup with no change in behavior: one formatter and import order, one command table in the CLI, one bounded file read for private files, a shared process helper in the watcher, and `layout.py` split into three modules. CI also checks formatting and types.
- The wall-clock benchmark runs only with `RUN_PERFORMANCE_TESTS=1`.

### Added

- CONTRIBUTING, issue forms, and a private security reporting link.

## [0.6.5] - 2026-10-20

### Fixed

- A picture sent in a chat with SendUserFile showed as broken after an account switch. Claude loads it from the account that sent it, and that account is no longer signed in. The restart after a switch now points such a picture at its file on your Mac, so it shows in every account. The chat record keeps the original upload id, under another name, and its size does not change. On by default; `fix_chat_pictures: false` in the config turns it off. (From #17, merged into this line.)

## [0.6.4] - 2026-10-20

### Fixed

- After a switch, Claude asked to import cookies again although the logins were back. On every account change Claude also sets its `launchChromeImportPrompt` preference back to `pending`. A restore now sets it to `done`, changing only that value in `claude_desktop_config.json`.
- `browser-logins status` lost the restore time once a newer copy was saved, so a switch that did restore looked like one that did not. Status now shows `last_restore`.
- 329 chats were left alone as ties: their copies differed at the same last-activity time, mostly in being archived (224), their pull requests (49) or their titles. A tied chat now takes the copy that already holds everything the others hold: archived if any copy is, each pull request at the same or a later state, the later title or a person's rename, every trusted git folder and published page. Account-specific fields, such as Remote Control and interruption marks, no longer block that. Chats whose copies each hold something the others lack stay as they are (23 on 20-10-2026), so nothing is lost.

## [0.6.3] - 2026-10-20

### Fixed

- A switch could end without syncing chats. When Claude was opened again during the switch, the chat sync stopped and waited for the next quit, which could be a day away. During a switch the background helper now asks a Claude that opens to quit again, and the switch syncs once it is closed. Claude reopens by itself when the sync is done.
- Chat syncs were slow on a busy Mac: 92 seconds to check 29,000 chat files on 20-10-2026. The hash cache is now read in one query, and file details are read in parallel. The same check took 12 seconds on the same busy Mac.

## [0.6.2] - 2026-10-20

### Fixed

- Browser logins could stay gone after a switch. The switch put them back only at its end, after the chat sync, and only while Claude was closed. When Claude was opened again during that sync, for example by the sign-in page handing back to Claude, the restore was skipped and the built-in browser asked to import again. The switch now puts the logins back first, right after Claude quits.
- A restore that is missed anyway is remembered. The next quit puts the logins back, also after switching back to the account the copy came from, where an empty browser used to count as one you cleared yourself. `browser-logins status` shows it as `restore_pending`.

## [0.6.1] - 2026-10-20

### Fixed

- A switch could leave the new account on its old sidebar, with every section's Group by, Sort by and Show back to that account's old values. When Claude was opened again while the switch still synced chats, the sidebar step waited and never ran for that switch. On Claude versions that keep the sidebar per account, the switch now copies the sidebar first, right after Claude quits, and syncs chats after. The copy already carried each section's view settings; it now runs before Claude can come back.

## [0.6.0] - 2026-10-20

### Added

- Browser logins, off by default. Claude clears its built-in browser on every account change. With `configure --sync-browser-logins --apply`, the background helper saves a copy every 15 minutes and after an import, and the restart after a switch puts it back before Claude opens. A browser you cleared yourself stays cleared.
- `browser-logins snapshot`, `restore` and `status` commands.

## [0.5.4] - 2026-10-19

### Added

- The sidebar-groups skill, to rebuild groups by hand through the Code tab's sidebar tools.

### Fixed

- On Claude versions that keep groups per account on Anthropic's servers, a switch showed that account's old groups. The restart after a switch now copies the groups of the account you just left into the new account and sets Claude's own pending-upload flag, so Claude saves them to that account. It changes nothing when the signed-in account, a waiting upload or Claude's settings sync does not match. Pins stay per account on these versions.
- 0.5.3 said Claude clears the local copy at every sign-in. Claude keeps every account's copy and loads the server copy unless the upload flag names the signed-in account.

## [0.5.3] - 2026-10-17

### Changed

- On Claude versions that keep pins and groups per account on Anthropic's servers, sync leaves the sidebar alone and reports `per-account`. Those versions seemed to clear the copy on disk at every sign-in, so a copied group list was dropped or never read, and a failed write could block every later sidebar sync. Old sidebar journals no longer count as pending recovery there.

### Fixed

- A deleted routine came back when an account folder last used before the delete joined the sync. Deletes are now remembered, so the old copy is ignored and removed. A routine made again later still syncs.

## [0.5.2] - 2026-10-10

### Added

- `scripts/closed-sync-test.command`, a double-click test of one sync with Claude closed. It keeps a log.
- The limits found in a live test on Claude Desktop 2.31226.1, and install steps for AI agents.

### Fixed

- Pins and groups were skipped for every account when one chat was filed under a group that no longer exists. That chat now counts as ungrouped, as Claude shows it.
- A new account with no chat never joined the sync. Its empty folder now joins the next time Claude closes (#12).
- A routine reached the other accounts without its permission mode and ran in manual there. The mode and saved approvals now sync with it (#11).

## [0.5.1] - 2026-10-03

### Added

- A safe main-account choice for pins and groups, at install and with `keep-sidebar` (#6, #7, #8, #10).
- Install and update with one Terminal command (#9).

### Changed

- Sync runs only while Claude is closed (#5).
- A run counts as finished only when pins, groups and routines finished too.

### Fixed

- New accounts and stuck restarts (#5).

## [0.5.0] - 2026-09-30

### Added

- Chats, pins and groups stay in step across account switches (#4).

## [0.4.1] - 2026-09-07

### Fixed

- Account sync and installation recover from an interrupted run.

## [0.4.0] - 2026-09-04

### Added

- Claude Code routines sync across accounts.

## [0.3.1] - 2026-09-02

### Fixed

- Sidebar records are reconciled safely.

## [0.3.0] - 2026-09-01

### Added

- Pins and custom groups sync across accounts.

## [0.2.0] - 2026-09-01

### Added

- First numbered release: Claude Code chat history syncs across accounts.
