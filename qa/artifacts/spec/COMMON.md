# Rules for every agent

CrimsonPath is a macOS Finder replacement written in Blood (`apps/crimsonpath/`, `crates/`) with a native
bridge in `apps/crimsonpath/csrc/`. Read the Blood skill first. The user's full request is in
`qa/artifacts/spec/REFINEMENT_SPEC.md`; your brief names your sections. This Mac runs macOS 27.

## Parallel work: keep your edits mergeable
Other agents are editing their own copies of this code right now; an engineer 3-way merges them.
- Put new logic in new files (`apps/crimsonpath/<area>.blood`, `apps/crimsonpath/csrc/cp_<area>.m` added to
  `c_sources` in `package.blood`). Hook into existing files with as few lines as possible.
- No renames, reformatting or cleanup of code outside your task.
- Smallest change that does the job. Reuse what exists. Add a small test for new logic.
- Prefer native AppKit where the bridge can host it. Do not rewrite the file list as NSOutlineView;
  if something truly needs that, say so in your report.
- Keep workspaces, AI agents, panes, saved layouts and tabs working.

## Safety (the user is using this Mac)
- Never create, modify, move, rename, delete, tag, download or evict anything in the real home
  folders, including iCloud Drive (`~/Library/Mobile Documents`). Read-only browsing is fine.
- All write tests use files under `qa/artifacts/data/` in your copy, named with prefix `cp2test-`.
  Restore anything you move to Trash, and report anything you could not restore.
- Always run the app with `--profile-dir <your copy>/qa/artifacts/prof`.
- Kill only processes you started, by PID. Never `pkill`.
- Do not move the real mouse, post system-wide input events, drive other apps, open files in other
  apps, or change system settings.

## Verifying
- `blood check && blood test && ./bin/app && python3 qa/run_qa.py --app build/CrimsonPath.app --out-dir qa/artifacts/<you>/shots`
- `--qa-port` drives the app (see `qa/run_qa.py`, `apps/crimsonpath/qa_server.blood`); injected input goes
  to the first window only. QA mode polls every 30 ms, so measure idle CPU without it.
- The QA `screenshot` action captures only the app's Metal layer (glass areas come out transparent).
  For the real composited window: read `cg_wid` from QA state, then
  `screencapture -x -o -l<cg_wid> out.png`. Look at your screenshots.

## Facts about the platform layer
- The Blood UI package under `~/.cache/blood/v1/pkgs/` is read-only; its Mac shell is `mac/shell_mac.m`.
  It can host sibling NSViews (search `hosted_sibling`).
- The shell sends only the left button to Blood; our bridge injects right and middle clicks.
- `View.on_input` must be attached after the container closes.
- The main thread pumps events in NSDefaultRunLoopMode, so the Blood loop seems to stall during a
  native drag session (observed, not confirmed).

## Finish
Write `qa/artifacts/<you>/REPORT.md`: what works and how you verified it, what does not, what you did
not verify, and the files you changed. Do not call anything done just because it compiles.
