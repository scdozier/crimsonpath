# Finder parity spec (the user's review of CrimsonPath next to Finder)

"Fairly close structurally, but Finder still looks considerably more polished, information-dense and native."
Keep our own features (Workspaces, AI Agents, Installed, Free Up Space). Point sizes below are starting
targets; the user's screenshot was scaled, so do not copy its pixels. Compare both apps while ACTIVE: Finder
was inactive in the screenshot, which greys its traffic lights, sidebar icons and toolbar controls.

## 1. File list
- Rows far too tall (~27px vs Finder's ~16px equivalent; cut ~40%), show about twice as many files.
- Real application icons, not folder icons. No `.app` extension; localized app names. Kind "Application".
- No disclosure arrows on applications; only real directories expand. Clearer child indentation.
- Application sizes in MB/GB. System applications included. Modification date AND time.
- Localized dates ("Dec 28, 2026 at 2:51 PM", not "28 Dec 2026"), with Today / Yesterday.
- Names regular weight (not bold). Metadata text bigger and consistent. Folder icons bigger, system-like.
- Continuous subtle alternating row backgrounds (no vertical gaps), not pill-like rows.
- Stronger system selection colour. Native-looking overlay scrollbar. Consistent size alignment/placeholders.

## 2. Column headers
- No grey backgrounds behind titles, no blue pill on Name: subtle sort indicator with up/down chevron.
- Thin vertical separators between columns. Compact header, labels aligned with their column contents.
- Default order: Name, Date Modified, Size, Kind. Header says "Date Modified". Name takes less, metadata more.

## 3. Toolbar
- Bigger symbols (15-17pt), native SF Symbols with proper weights.
- Grouped rounded containers: back/forward in one capsule with a separator; view modes as a segmented
  control with an inset selected segment; rounded lightly-shaded search field 180-220px wide, labelled
  "Search" if it searches the filesystem.
- Fewer icons: secondary actions in an ellipsis menu; settings and theme toggle out of the toolbar
  (app menu / settings, follow system appearance).
- Restrained title weight, subtle bottom separator, translucent material.
- Arrangement: left = sidebar toggle, back/forward, folder title; flexible space; then view modes,
  group/sort, share/tags/more, search.

## 4. Sidebar (the list is too spacious while the sidebar is too cramped)
- Bigger icons and text, taller rows, roomier selection with more horizontal inset.
- Section headings bigger, medium weight, secondary colour; more space between sections.
- Consistent icon tint; real SF Symbols for each item. Native translucent material, lighter divider.
- Workspaces and Tools collapsible so they don't compete with primary navigation. Plus button larger,
  shown on section hover.
- Storage widget: no enclosing card, better contrast and layout, more bottom padding.
  "MacBook Pro" must never wrap mid-word; truncate if needed.

## 5. Typography (biggest contributor to "not native")
Window title 13-14 semibold; sidebar items 13 regular; section headings 11 semibold; file names 13 regular;
metadata 12-13 regular; column headers 11-12 medium; status bar 11-12 regular; toolbar and sidebar symbols
15-17; file icons 16x16.
Use the system SF Pro font through native APIs, no unnecessary bold, baseline-align text with icons, system
semantic colours for primary/secondary text, correct Retina rendering.

## 6. Unnecessary chrome
- Breadcrumb bar showing only "Macintosh HD": hide when redundant or move to the bottom.
- ⌘L hint only while using the path field. Fewer horizontal separators. Status bar stays, better type,
  optional. Bottom-right -/+ controls move into View Options or become a native-size slider.
- Notifications/toasts must not cover file rows.

## 7. Window appearance
Native corner radius, shadow and border; traffic lights vertically centred with proper spacing; native
active/inactive appearance; sidebar material extends through the title bar; softer boundaries between
toolbar, sidebar and content; Liquid Glass toolbar controls where supported; clean white list background
(light mode).

## 8. Filesystem correctness (P0, before cosmetics)
App bundles must not behave as ordinary folders.
- Icons: NSWorkspace iconForFile. App detection: NSURLIsApplicationKey; packages: NSURLIsPackageKey.
- Names: FileManager displayNameAtPath. Kinds: NSURLLocalizedTypeDescriptionKey / UTType.
- Sort: localizedStandardCompare. Dates: NSDateFormatter. Sizes: NSByteCountFormatter.
- Explicit "Show Package Contents" action.
- Applications location merges /System/Applications like Finder.

## Priorities
P0: app bundles; real file and app icons; system apps; correct sizes, kinds, names.
P1: row height; typography; grouped toolbar; sidebar sizing; hierarchy indentation and arrows; TABS.
P2: column headers; breadcrumb removal; search field; materials and separators.
P3: storage widget and status bar.

## Tabs (P1)
- Native macOS-style tab bar beneath the toolbar, hidden with a single tab unless enabled; rounded active
  tab, centred folder names, close button on hover, + button at far right, overflow with many tabs.
- Drag to reorder; drag a tab out into its own window; drag files onto a tab to navigate and transfer.
- Each tab keeps its own history, selection, scroll position, sorting and view mode. Right-click menu.
- Cmd-T new, Cmd-W close, Cmd-Shift-T reopen, Ctrl-Tab next, Ctrl-Shift-Tab previous, Cmd-Shift-\ show all,
  Cmd-Shift-D Desktop, Cmd+double-click folder opens it in a new tab. Merge All Windows, Move Tab to New
  Window, Close Other Tabs.
- Investigate native NSWindow tabbing through the Blood/AppKit bridge before building a custom one.
