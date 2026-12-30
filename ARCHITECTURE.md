# CrimsonPath Architecture

CrimsonPath is a native macOS Finder-class file manager and developer companion written in **Blood `0.0.26`** with targeted Objective-C (`csrc/*.m`) bridges to macOS system frameworks. It compiles ahead of time to a single Apple silicon (`arm64`) native executable with zero Electron, zero webview, and zero JavaScript runtime.

## Workspace Layout

Declared in [`workspace.blood`](workspace.blood) with locked Blood `0.0.26` dependencies in [`package.lock`](package.lock):

| Member | Role |
| --- | --- |
| [`crates/core/`](crates/core/) (`cp.core`) | Domain types (`FsEntry`, panes, tabs, workspaces, sort/view modes, undo records), path/format helpers, local time formatting, and Markdown heading extraction. Time zone loading reads system data; the core crate has no native bridge. |
| [`crates/store/`](crates/store/) (`cp.store`) | SQLite persistence via Blood's `pkg/bsqlite` (`CrimsonStore`) for workspaces, pinned favorites, custom tags registry, saved layouts, recents, and profile settings. |
| [`crates/fs/`](crates/fs/) (`cp.fs`) | Filesystem listing, search, symlink-safe Trash/cleanup scanners (`cleanup_extra.blood`, `dev_clean.blood` for stale `node_modules`), Tidy Downloads planner (`tidy.blood`), file operations (`ops.blood`), and a small C bridge (`csrc/cp_fs_dates.c`) reading macOS `ATTR_CMN_CRTIME` / `ATTR_CMN_ADDEDTIME` without downloading cloud files. |
| [`crates/tools/`](crates/tools/) (`cp.tools`) | Read-only local AI agent log/SQLite scanners (`agents.blood`: Augment, Codex, Claude Code, Cursor, Grok, OpenCode, Gemini), APFS disk stats (`apfs_disk.blood`), package manager / Homebrew inspection (`packages.blood`, `pkg_meta.blood`), system info (`sysinfo.blood`), and allowlisted Docker/OrbStack cleanup (`docker_clean.blood`). |
| [`apps/crimsonpath/`](apps/crimsonpath/) (`crimsonpath`) | The macOS desktop application (`crimsonpath.main`): TEA (`AppState` / `AppMsg` / `update` / `draw`) multi-window runner, Liquid Glass toolbar integration, virtualized Icons/List/Group by Kind/Group by Date views, built-in Split Markdown & Code Editor, Spotlight search, Network Bonjour/NetFS, Quick Look preview, native Settings window, and Objective-C bridges under [`apps/crimsonpath/csrc/`](apps/crimsonpath/csrc/). |
| [`mac/`](mac/) | Canonical [`mac/Info.plist`](mac/Info.plist), dylib self-containment auditor ([`mac/audit-dylibs.sh`](mac/audit-dylibs.sh)), source setup ([`mac/setup.sh`](mac/setup.sh)), and DMG packager ([`mac/build-dmg.sh`](mac/build-dmg.sh)). |
| [`qa/`](qa/) | Automated QA driver (`qa/run_qa.py`) exercising the app over `--qa-port` with isolated test fixtures under `qa/artifacts/data/` and `--profile-dir`. |

## Application Runtime Model

### TEA State & Multi-Window Runner
- `apps/crimsonpath/main.blood` drives `ui.app.Runner<WinId, AppMsg>` (Blood's Metal-backed `pkg/ui` desktop shell) with O(1) active-window swapping into `AppState`.
- `update(mut s, msg, mut cmds)` is pure with respect to AppKit FFI (requiring only `{ std.sys.Fs, std.sys.Process, std.sys.Clock }`), keeping 200+ unit tests fast and headless.
- Native AppKit side effects (toolbar glass sync, native Settings window, file panels, Finder tag writes, metadata-preserving safe saves via `fcopyfile`, Quick Look previews, copy jobs, drag sessions) flush on the same main-loop turn inside `flush_pending_macos_ops`.

### Event-Driven Background Workers & Pipe Wakeups (Zero Idle Polling)
- Heavy I/O runs off the UI thread on Blood `std.tasks` worker tasks (`git`, `node_modules`, package audit, cleanup) or GCD background queues inside `apps/crimsonpath/csrc/*.m` (Spotlight `NSMetadataQuery`, Bonjour `NWBrowser`, Quick Look thumbnailing, async copy jobs, FSEvents/vnode directory watches).
- Native workers signal non-blocking `FD_CLOEXEC` pipes registered with `ui.app.Runner` (`r.sh.fd(...)`). When idle (without `--qa-port`), the main loop sleeps in the OS runloop with zero polling timers.

### Native macOS Bridges (`apps/crimsonpath/csrc/`)
Focused, single-responsibility Objective-C ARC modules linked only against Apple system frameworks (`/System/Library/Frameworks/*` and `/usr/lib/*`):
- `cp_glass.m`: Native 36pt Liquid Glass (`NSGlassEffectView` / `NSToolbar` capsules) toolbar & search field hosted as sibling AppKit views over the Metal canvas.
- `cp_macos.m` / `cp_undo.m` / `cp_safesave.m`: AppKit menus, inline rename field, Trash/restore, single-instance Unix socket IPC, and `fcopyfile(3)` xattr/ACL preservation for atomic editor saves.
- `cp_tags.m`: Finder-compatible `com.apple.metadata:_kMDItemUserTags` binary plist read/write (`XATTR_NOFOLLOW`) and Spotlight tag discovery.
- `cp_cloud.m` / `cp_places.m` / `cp_views.m`: Non-downloading iCloud/dataless (`SF_DATALESS`) checks via `lstat`/`getxattr`, mounted volumes, cloud drives, and folder sizing.
- `cp_search.m` / `cp_preview.m` / `cp_copy.m` / `cp_drag.m`: Spotlight search, Quick Look previews & thumbnails, `copyfile(3)` copy/move jobs, and native drag-and-drop.
- `cp_network.m` / `cp_settings.m` / `cp_getinfo.m` / `cp_tabs.m` / `cp_memory.m`: Bonjour service browsing & NetFS mounting, native Settings window, Finder-style Get Info windows (`⌘I`), tab menu sync, and `DISPATCH_SOURCE_TYPE_MEMORYPRESSURE` cache trimming.
- `cp_cleanup.m` / `cp_devtools.m` / `cp_import.m` / `cp_md.m`: Bounded cleanup scanner & allowlisted `posix_spawn` Docker cleanup, Developer Tools launcher/inspection, Finder bookmark/layout import, and local-safe Markdown image loading/decoding.

### Bounded Memory & Caches
- Virtualized file lists (`browser_virtual.blood`) and virtualized editor lines (`editor_extra.blood`, with 128-line `pkg/syntax` lexer checkpoints and zero-copy borrowed Markdown AST caching) build UI nodes strictly in proportion to the visible viewport.
- Thumbnail, icon, and undo caches are byte- or count-bounded (`EDITOR_UNDO_MAX_BYTES = 4 MiB`) and trim automatically on macOS memory-pressure notifications (`cp_memory.m` + `memory.blood`).
- Spotlight queries, Bonjour browsing, and cleanup scans start on demand.
