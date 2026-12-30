## Dedicated Agent — Reduce Active Memory Usage by 50%

Assign one agent to investigate and reduce the application's active memory usage. Target a 50% reduction from the measured baseline.

First, measure the current application using macOS memory profiling tools. Record the app's memory footprint after it has finished loading and settled, using the same Mac, build configuration and test data for the before-and-after comparison.

Measure these scenarios separately:
1. Open a single window showing Downloads.
2. Open a single window showing iCloud Drive.
3. Browse a directory containing many files and thumbnails.
4. Open multiple tabs and panes.
5. Navigate repeatedly between folders, then close tabs and windows.

Record memory at startup, after loading each scenario, and after the application has been idle. Track peak memory as well as the settled footprint. If the app uses helper processes, measure those too.

Investigate the largest contributors, including:
- File metadata and directory caches.
- Thumbnail and file icon caches.
- Image decoding and retained image buffers.
- Eager loading of offscreen rows and collapsed folders.
- Duplicate data across tabs, panes and the native bridge.
- File watchers, background tasks and retained callbacks.
- Views and controllers that remain in memory after closing.
- Memory that grows during repeated navigation.

Prioritize changes based on profiling results. Use lazy loading, bounded caches, shared resources and proper cleanup where they address measured problems. Respond to macOS memory pressure.

Retest with the same scenarios and report the baseline, result and percentage change for each. Aim for at least a 50% reduction in the settled memory footprint for the primary single-window scenarios, while also checking peak memory and repeated-navigation growth.

Verify that browsing, scrolling, icons, thumbnails, iCloud status, tabs and panes remain responsive and correct. If the 50% target is not achieved, report the measured improvement, remaining major contributors and practical next steps.

# Finder Replacement — Native macOS Polish and Behavioral Fixes

Perform another refinement pass against native macOS Finder on macOS 26. Focus on interaction fidelity, visual consistency, and filesystem behavior.
Preserve our additional functionality, including workspaces, AI agents, multiple panes, saved layouts, and the drop shelf.
Avoid introducing additional permanent UI elements.

## P0 — Drag and Drop

The current drag-and-drop experience is visually messy and does not provide sufficient feedback about the destination.
- Use native macOS dragging sessions wherever possible.
- Display a clean, translucent drag preview containing the file icon and filename.
- For multiple files, display a stacked preview with an item-count badge.
- Do not drag an entire rectangular table row or its background.
- Avoid duplicated text, ghost rows, flickering, and rendering artifacts.
- Keep the original selection visible during dragging.
- Immediately highlight a valid destination folder when hovering over it.
- Use the system accent color for destination highlighting.
- Highlight the entire destination row, not just the folder icon.
- Only highlight one destination at a time.
- Remove the previous highlight immediately when leaving a target.
- Support destination highlighting in the sidebar, file list, icon view, tabs, breadcrumbs, and additional panes.
- Highlight the current directory when dragging over empty file-list space.
- Clearly indicate invalid destinations.
- Prevent dropping a folder into itself or its descendants.
- Support spring-loaded folders that open after hovering briefly.
- Restore the previous location when a spring-loaded drag is canceled.
- Automatically scroll when dragging near the edges of a pane.
- Allow dragging between windows, tabs, panes, Finder and external apps.
- Support Option-drag to copy.
- Support Command-Option-drag to create an alias.
- Display the appropriate copy, move, alias or prohibited cursor badge.
- Match Finder's default move/copy behavior across filesystem volumes.
- Support Escape to cancel dragging cleanly.
- Provide native file conflict handling with Replace, Keep Both, Skip and Cancel where applicable.
- Clear all temporary drag state when the operation completes or fails.

## P0 — Undo and Redo

File operations currently cannot be undone as expected. Implement a proper undo/redo system for filesystem operations.
- Command+Z — Undo.
- Command+Shift+Z — Redo.
- Also support Control+Z as a convenience shortcut when the file browser has focus.
- Integrate with the native Edit menu.
- Dynamically update menu labels, such as Undo Move and Undo Rename.
- Support multiple levels of undo and redo.

Operations that should support undo include: moving files and folders; copying files and folders; renaming files and folders; moving items to Trash; creating folders; duplicating files; batch renaming; creating aliases; applying and removing tags; drag-and-drop operations.

Treat a multi-file operation as a single undoable action.
Ensure undo never silently overwrites an existing file or deletes a subsequently modified file. Handle conflicts safely.
Do not advertise undo for permanent deletion unless recovery is actually possible.
Investigate NSUndoManager and native responder-chain integration through the Blood/AppKit bridge.
Ensure text-field undo remains independent of filesystem undo.

## P0 — Sidebar Liquid Glass Regression

The sidebar has lost its translucent glass appearance. It currently looks like a solid white rounded rectangle placed inside a thick gray frame. This is especially noticeable along the left, bottom and right edges.

Restore the native macOS 26 sidebar appearance.
- Use native Liquid Glass or appropriate AppKit visual effect materials.
- Restore genuine background translucency and vibrancy.
- Allow subtle background colors to diffuse through the material.
- Remove the opaque white sidebar background.
- Remove the thick gray outer gutter.
- Remove the heavy vertical divider.
- Avoid the appearance of a window inside another window.
- Match Finder's floating sidebar geometry and corner radius.
- Use subtle system-provided edge highlights and shadows.
- Ensure the material extends naturally behind the traffic lights.
- Maintain consistent material treatment from top to bottom.
- Use adaptive system colors for active and inactive windows.
- Respect dark mode, Reduce Transparency and Increase Contrast.
- Do not simulate glass using gradients or a hardcoded white opacity.
- Do not introduce a purple or colored tint.

Investigate NSGlassEffectView, NSVisualEffectView, native split-view sidebar behavior and window background configuration. Check for opaque parent views, backing layers or drawing operations that may be preventing the glass material from rendering.

## P1 — Sidebar Layout

- Slightly reduce excessive horizontal whitespace.
- Improve alignment between section headings, icons and labels.
- Use consistent SF Symbol sizes and optical weights.
- Make selected sidebar items more visually distinct.
- Use a native rounded selection treatment.
- Add subtle hover feedback to interactive sidebar rows.
- Make all sidebar sections collapsible.
- Show section management controls on hover.
- Avoid displaying empty section headings with no useful content.
- The empty Workspaces section currently looks unfinished.
- Provide a contextual Add Workspace action.
- Keep Tags, Favorites and Locations behavior consistent.
- Support rearranging favorites through drag and drop.
- Support dragging folders into Favorites.
- Support removing favorites without deleting the actual folder.
- Support resizing, hiding and restoring the sidebar.
- Preserve sidebar width and collapsed sections across launches.

### Storage Indicator

The storage indicator is improved but still looks unfinished.
- Align the storage indicator with the sidebar content.
- Make the progress bar use the available sidebar width.
- Use a subtle system track with a restrained accent fill.
- Display used versus available storage accurately.
- Use warning colors only when available storage is low.
- Keep the storage indicator visually integrated with the glass material.
- Avoid introducing a separate card around it.

## P1 — Toolbar

The toolbar still lacks the grouped, translucent appearance of Finder.
- Use native toolbar controls and system materials wherever possible.
- Group back and forward navigation into a shared rounded capsule.
- Group view modes into a native segmented control.
- Give the active view mode a clearly visible selected background.
- Group related actions into logical toolbar groups.
- Increase consistency of icon sizes, weights and spacing.
- Reduce excessive spacing between related toolbar buttons.
- Improve hover, pressed, selected and disabled states.
- Add native tooltips to every icon-only action.
- Use an actual rounded search field with a subtle material background.
- The current Search control looks like floating text.
- Allow the search field to expand naturally when focused.
- Include a clear-search button when text is entered.
- Add a visible keyboard focus treatment.
- Support toolbar customization.
- Keep secondary actions inside the More menu.
- Maintain the current folder title and sidebar toggle.

Recommended arrangement:
[Sidebar] [Back Forward] Folder Name
[View Modes] [Sort/Group] [Actions] [More] [Search]

## P1 — View & Layout Popover

The current View & Layout panel needs a substantial redesign. It is oversized, visually flat, and contains too many unrelated actions. It obscures a large portion of the file list.

### Container
- Reduce the overall width and height.
- Use a native transient popover anchored to its toolbar button.
- Restore translucent material and native shadow treatment.
- Remove excessive internal whitespace.
- Dismiss when clicking outside or pressing Escape.
- Avoid a prominent close button on a transient popover.
- Align all controls to a consistent grid.
- Eliminate unnecessary nested backgrounds and cards.

### Organization
Separate commands according to their purpose.
View Options: icon size; text size; show hidden files; show inspector; show preview; show path bar; show status bar.
Pane Layout: single pane; side by side; stacked; three columns; main pane with two secondary panes; four panes.
Saved Layouts: existing saved layouts; save current layout; manage layouts.
Move unrelated actions elsewhere:
- New Folder belongs in File or the toolbar.
- Settings belongs in the application menu.
- Tidy Downloads belongs in a contextual actions menu.
- Drop Shelf belongs in its own appropriate action or view control.

### Controls
- Replace the current Icon Size minus/plus control with a native slider or segmented size selector.
- Use checkmarks or switches for persistent visibility preferences.
- Avoid highlighted blue text buttons for ordinary toggle actions.
- Verify that Show Inspector and Hide Inspector reflect actual state. Currently Hide Inspector is displayed even though an inspector is not apparent in the screenshot.
- Make layout diagrams smaller and more refined.
- Use consistent diagram dimensions and stroke weights.
- Remove heavy gray tile backgrounds.
- Use a subtle selection outline and accent-colored diagram.
- Center all layout names consistently.
- Avoid awkward wrapping such as "One Big, Two Small". Consider shorter names such as Main + Two.
- Use a consistent hover treatment.
- Display saved layouts as a compact native list.
- Show delete and rename actions on hover or through context menus.
- Avoid permanent X buttons beside every saved layout.
- Support renaming, updating and deleting saved layouts.

## P1 — File List

The file list is considerably improved, but several issues remain.

### Columns
- The Date Modified column is excessively wide. There is a large amount of unused whitespace between the dates and the Size column.
- Allocate additional space to filenames instead.
- Implement sensible default widths based on content.
- Support dragging column separators to resize.
- Support double-clicking separators to fit content.
- Support column reordering.
- Support right-clicking headers to show and hide columns.
- Remember column widths per folder or view configuration.
- Improve visibility of the sort direction indicator.
- Keep column header backgrounds subtle and consistent.
- Keep file sizes right-aligned.
- Preserve alignment during window resizing.

### Rows
- Slightly reduce the contrast of alternating row backgrounds.
- Keep row striping subtle enough that filenames remain the focus.
- Improve disclosure triangle visibility and hit targets.
- Ensure disclosure triangles align vertically with folder icons.
- Improve consistency of thumbnail bounding boxes.
- Preserve image aspect ratios.
- Improve visibility of generic document icons on white backgrounds.
- Use native selection and inactive-selection colors.
- Support full-row selection.
- Maintain a compact row height.
- Avoid layout shifts while thumbnails load.

### Filename Handling
- Use middle truncation for long filenames where practical.
- Preserve file extensions when truncating.
- Show the full filename in a tooltip when truncated.
- Support native inline renaming.
- Select only the filename stem when beginning a rename.
- Support click-pause-click and Return to rename.
- Support Escape to cancel renaming.
- Verify natural, localized filename sorting against Finder.
- Verify sorting of filenames containing numbers and punctuation.
- Verify whether temporary Office lock files beginning with ~$ should be visible under the current hidden-file preferences.

### Metadata
- Use consistent localized file type descriptions.
- Avoid raw or overly verbose type descriptions when a shorter native description exists.
- Ensure application bundles, packages and aliases are handled properly.
- Ensure folder sizes and unavailable values have consistent formatting.
- Use native date and byte-count formatting.

## P1 — Tabs

Ensure proper native tab support is implemented.
- Command+T opens a new tab.
- Command+W closes the current tab.
- Command+Shift+T restores the last closed tab.
- Control+Tab switches to the next tab.
- Control+Shift+Tab switches to the previous tab.
- Support opening folders in new tabs.
- Support tab reordering.
- Support dragging tabs into separate windows.
- Support merging windows into tabs.
- Support closing other tabs.
- Support tab overflow.
- Support dragging files onto tabs.
- Automatically activate a tab after hovering during a drag.
- Preserve independent navigation, scroll position, selection, sorting and view state for each tab.
- Hide the tab bar when only one tab is open unless configured otherwise.
- Use native macOS tab styling below the toolbar.

## P1 — Native Keyboard and Mouse Behavior

Verify these behaviors throughout the application.
- Command+C — Copy.
- Command+V — Paste.
- Command+Option+V — Move copied items here.
- Command+D — Duplicate.
- Command+A — Select all.
- Command+Delete — Move to Trash.
- Command+Shift+N — New folder.
- Command+I — Get Info.
- Command+F — Search.
- Command+Shift+G — Go to Folder.
- Command+Up — Navigate to parent.
- Command+Down — Open selected item.
- Command+[ — Back.
- Command+] — Forward.
- Command+Shift+. — Toggle hidden files.
- Command+1/2/3/4 — Switch views.
- Space — Quick Look.
- Return — Rename.
- Escape — Cancel current interaction.

Also verify: type-ahead filename selection; Shift-click range selection; Command-click multiple selection; Shift-arrow range selection; right-clicking an item selects it appropriately; right-clicking an existing selection preserves that selection; clicking empty space clears selection; trackpad swipe navigation; native momentum scrolling; keyboard focus follows the active pane; context menus adapt to files, folders, multiple selections and empty space.

## P2 — Status Bar

- The bottom status bar is currently very plain.
- Add subtle separation from the file list.
- Use consistent horizontal padding.
- Display selected count and total count.
- Display combined selected file sizes where appropriate.
- Display available storage consistently.
- Support hiding and showing the status bar.
- Ensure the last file row is never partially obscured by it.
- Keep the status bar synchronized with the active pane.

## P2 — Window and Rendering Polish

- Match native macOS window corner geometry.
- Eliminate the thick gray framing around the sidebar.
- Use consistent materials across sidebar, toolbar and popovers.
- Ensure window activation and deactivation update visual states.
- Avoid unnecessary borders and nested rounded rectangles.
- Use system font rendering and Retina-aware drawing.
- Eliminate flicker during resizing and sidebar toggling.
- Avoid repainting the entire file list during hover and drag operations.
- Keep scrolling responsive in directories with thousands of files.
- Load thumbnails and expensive metadata asynchronously.
- Preserve selection and scroll position during filesystem refreshes.
- Refresh automatically when files change outside the application.

## Implementation Guidance

This application is written in Blood with a macOS native bridge. Prefer native AppKit behavior and controls wherever feasible. Investigate the existing bridge before implementing custom replacements.

Relevant APIs to evaluate: NSWindow, NSToolbar, NSSegmentedControl, NSSearchField, NSSplitViewController, NSOutlineView, NSTableView, NSVisualEffectView, NSGlassEffectView, NSPopover, NSDraggingSession, NSDraggingItem, NSDraggingDestination, NSPasteboard, NSUndoManager, NSWorkspace, NSFileManager, NSMenu, NSWindow tabbing, Quick Look.

Extend the Blood-to-AppKit bridge where necessary. Do not replace working native components with manually drawn approximations solely for styling purposes.

## Acceptance Criteria

Compare the application side by side with native Finder using the same directory, window dimensions, display scaling and active-window state.
Test all of the following before considering the work complete:
1. Drag one file over several different folders.
2. Drag multiple files into a sidebar destination.
3. Drag files between two panes.
4. Drag files between this application and Finder.
5. Hover over a folder until it opens.
6. Cancel an active drag with Escape.
7. Move files and undo the operation.
8. Rename multiple files and undo the operation.
9. Trash files and undo the operation.
10. Verify undo and redo through multiple consecutive operations.
11. Verify sidebar translucency over different desktop backgrounds.
12. Verify light mode, dark mode and inactive-window appearance.
13. Resize columns and restore the application.
14. Open multiple tabs and verify independent state.
15. Test a directory containing at least 10,000 files.
16. Confirm existing workspace, AI and multi-pane functionality remains intact.

Prioritize filesystem correctness and interaction behavior first, followed by native materials and visual refinement.

# Additional Refinements — macOS 27 Golden Gate and iCloud Drive

Target native macOS 27 Golden Gate Finder as the visual and behavioral reference.

## P0 — Missing File and Folder Icons

The iCloud Drive view is currently missing most of its icons.
- Folders have no visible blue folder icons.
- Many documents have completely blank icons.
- Some documents display extremely faint generic icons.
- PNG, JPEG and HEIC files are missing thumbnails or fallback icons.
- PDF icons are barely recognizable.
- Expanded and collapsed directories lack proper visual distinction.
- Disclosure arrows are excessively faint.
- Nested directory hierarchy is difficult to follow.

Fix the underlying icon rendering pipeline.
- Every file and directory must immediately display an icon.
- Use native macOS folder icons.
- Use native special-folder icons where available.
- Respect custom folder icons and folder colors.
- Use native application-specific document icons.
- Display native file-type icons before thumbnails become available.
- Never leave an empty icon position while loading.
- Never require downloading a cloud file to determine its basic icon.
- Preserve icon colors when a row is selected.
- Cache icons by content type where appropriate.
- Retrieve file-specific icons asynchronously.
- Invalidate cached icons when files or custom icons change.

Investigate: NSWorkspace.icon(forFile:), NSWorkspace.icon(for:), UTType, QLThumbnailGenerator, NSURL resource properties.

Use the same icon rendering pipeline for local files, iCloud Drive, external volumes and network locations.

## P0 — iCloud Drive Performance

iCloud Drive is noticeably slower than native Finder. Profile the existing implementation before making changes. Identify where time is spent during directory enumeration, metadata retrieval, icon generation, thumbnails and inspector rendering.

### Directory Enumeration
- Never perform blocking filesystem operations on the main UI thread.
- Enumerate only the directory currently being viewed.
- Do not recursively enumerate collapsed directories.
- Load child directories lazily when expanded.
- Retrieve basic metadata in batches.
- Prefetch required resource properties during enumeration.
- Avoid repeated filesystem calls for the same item.
- Display available filenames and folder icons immediately.
- Populate secondary metadata progressively.
- Do not wait for every item's metadata before displaying the list.
- Cache recently visited directories.
- Refresh cached directories asynchronously.
- Cancel obsolete requests when navigating away.
- Prevent stale requests from updating a newly opened directory.

### Cloud File Handling
- Never implicitly download every file when opening a directory.
- Never download files solely to generate list-view icons.
- Never read file contents to determine basic file types.
- Avoid calculating recursive folder sizes during enumeration.
- Avoid opening cloud-only files to determine dimensions.
- Avoid unnecessary file coordination and repeated metadata queries.
- Detect whether files are locally available before requesting previews.
- Use metadata supplied by the filesystem whenever possible.
- Limit concurrent background metadata requests.
- Prioritize visible rows over offscreen rows.
- Avoid reloading the entire table when one cloud item changes.
- Keep scrolling and navigation responsive during synchronization.

### Investigate These Potential Bottlenecks
- Synchronous NSWorkspace icon requests for every file.
- Synchronous Quick Look thumbnail generation.
- Repeated stat/access calls across the Blood/native bridge.
- Reading file contents to identify file formats.
- Blocking iCloud metadata requests.
- Recursively enumerating expanded and unexpanded directories.
- Inspector automatically downloading selected files.
- Rebuilding every row after individual metadata updates.
- Excessive native bridge calls per item.
- Waiting for all cloud metadata before rendering.
These are investigation targets, not confirmed root causes.

### Performance Targets
- Cached folder navigation should feel instantaneous.
- Target first visible rows within 100ms for cached directories.
- Target first visible rows within 300ms when local directory metadata is available.
- Never block the UI while waiting for network responses.
- Maintain smooth scrolling while metadata loads.
- Ensure large directories remain interactive.
- Browsing cloud-only files should not initiate content downloads.
Record before-and-after performance measurements.

## P0 — Missing iCloud Status Indicators

Native Finder displays cloud status icons immediately before the Date Modified column. Our application currently displays none. Implement native iCloud status handling for both files and folders.

Support the following states where available: stored exclusively in iCloud; downloaded locally; downloading; uploading; waiting to upload; Keep Downloaded; synchronization errors; insufficient iCloud storage; ineligible for synchronization; unknown or temporarily unavailable status.

Visual behavior:
- Reserve a consistent, narrow status area at the right of Name.
- Display the native cloud download symbol for cloud-only items.
- Display circular progress indicators during transfers.
- Avoid unnecessary indicators for ordinary downloaded files.
- Do not display cloud status as verbose text beside filenames.
- Provide explanatory tooltips.
- Update status without refreshing the entire directory.
- Support an optional dedicated iCloud Status column.
- Keep status indicators separate from file tags.
- Show aggregate transfer progress in the sidebar when appropriate.

Context menu actions where supported: Download Now; Remove Download; Keep Downloaded; Share; Copy iCloud Link.
Use supported native APIs and expose only actions that are available for the selected item.

Investigate: isUbiquitousItemKey, ubiquitousItemDownloadingStatusKey, ubiquitousItemIsDownloadingKey, ubiquitousItemIsUploadingKey, ubiquitousItemIsUploadedKey, ubiquitousItemDownloadingErrorKey, ubiquitousItemUploadingErrorKey, startDownloadingUbiquitousItem(at:), evictUbiquitousItem(at:), NSMetadataQuery.

Do not infer cloud availability from file size or filename.

## P1 — Golden Gate Color Matching

The current application is excessively white and visually flat. Native Finder has more depth, softer neutral grays, more distinct secondary text and better separation between interface surfaces.

Audit all custom colors throughout the application.
- Remove hardcoded white backgrounds where native materials apply.
- Remove hardcoded blue selection and control colors.
- Remove hardcoded gray metadata colors.
- Remove unnecessary opacity adjustments on file icons.
- Remove any global tint or custom color overlay.
- Use native semantic colors throughout.
- Match Golden Gate's active and inactive window appearances.
- Respect the user's system accent color.
- Respect the user's Liquid Glass appearance settings.
- Respect accessibility and contrast preferences.
- Avoid purple or artificial color tints.

Investigate native NSColor values: windowBackgroundColor, controlBackgroundColor, textBackgroundColor, labelColor, secondaryLabelColor, tertiaryLabelColor, separatorColor, controlAccentColor, selectedContentBackgroundColor, unemphasizedSelectedContentBackgroundColor, selectedMenuItemTextColor, alternatingContentBackgroundColors.

Ensure dynamic colors remain dynamic across appearance changes. Do not prematurely convert them into fixed RGB colors.

## P1 — Golden Gate Sidebar Regression

The sidebar still appears to be a white card inside a gray frame. Golden Gate uses an edge-to-edge sidebar with adaptive glass materials.
- Remove the inset white sidebar card.
- Remove the surrounding gray frame.
- Extend sidebar material to the window edges.
- Match Golden Gate's sidebar corner geometry.
- Restore genuine translucency, diffusion and vibrancy.
- Allow subtle wallpaper and underlying content influence.
- Restore the native edge highlight and material separation.
- Remove the heavy vertical border.
- Restore native sidebar selection styling.
- Make the current location more visually obvious.
- Increase sidebar icon optical weight slightly.
- Improve section label contrast.
- Restore colored symbols when the window is active.
- Allow macOS to dim symbols when the window becomes inactive.

Check whether custom background drawing is covering the native material. Investigate native sidebar configuration before implementing custom glass drawing.

## P1 — File List Visual Consistency

Compared with Finder, our file list looks washed out.
- Increase disclosure triangle contrast.
- Increase folder icon visibility.
- Improve filename and icon alignment.
- Make metadata slightly more readable.
- Improve visual distinction between folders and documents.
- Match native hierarchy indentation at every nesting level.
- Keep row heights consistent throughout the hierarchy.
- Use subtle alternating row backgrounds.
- Add Finder-style horizontal row insets.
- Apply subtle corner rounding to alternating rows.
- Apply native selection corner rounding and margins.
- Avoid the current harsh rectangular blue selection spanning directly from the sidebar to the inspector.
- Preserve the visibility of tags on selected rows.
- Improve the visibility of column header sort indicators.
- Increase contrast of active column headings.
- Prevent excessive filename truncation.

## P1 — Toolbar Still Needs Golden Gate Styling

The toolbar continues to look like standalone symbols placed on a white background.
- Group navigation arrows inside a glass capsule.
- Group view modes into a native segmented control.
- Use a proper selected segment background.
- Group related toolbar actions.
- Restore the rounded search field background.
- Support native toolbar hover and pressed feedback.
- Improve icon optical weight.
- Match native spacing between toolbar groups.
- Restore adaptive material backgrounds.
- Include native Share and Tags actions where appropriate.
Prefer actual NSToolbar and native controls over custom drawing.

## P1 — Inspector Is Incomplete

The inspector currently contains a large empty region above the selected filename. The selected item in the screenshot is a PNG, yet no preview or meaningful fallback icon is displayed.
- Display the selected file's preview when locally available.
- Display a large file-type icon when a preview is unavailable.
- Display cloud status for cloud-only files.
- Provide a Download or Load Preview action when required.
- Never leave an unexplained blank preview region.
- Do not automatically download large remote files on selection.
- Cancel preview requests when selection changes.
- Prevent stale previews from appearing for a different file.
- Make inspector width adjustable.
- Improve information label and value alignment.
- Display tags using actual colored tag indicators.
- Use native Quick Look terminology instead of Peek.
- Improve the visual styling of Open, Quick Look and Copy Path.
- Preserve more horizontal space for the main file list.
- Support hiding and restoring the inspector.
- Handle multiple-file selection with aggregate information.

## P2 — Additional Issues Visible in the Screenshot

- The selected iCloud Drive sidebar location is difficult to identify.
- The empty Workspaces heading consumes unnecessary space.
- The storage progress indicator is disproportionately short.
- The sidebar background lacks visual separation from the file list.
- The toolbar search field has no visible boundary.
- The file hierarchy arrows almost disappear against white rows.
- The file list column headers look undersized.
- The inspector consumes significant space without providing a preview.
- Some filenames are truncated unnecessarily.
- The selected row lacks Finder's horizontal inset.
- The status bar should report selection information consistently.
- Cloud synchronization state is completely absent.

## Required Regression Testing

Test local Downloads and iCloud Drive independently.
1. Open a directory containing 1,000 cloud-only files.
2. Verify no file contents are downloaded during enumeration.
3. Expand several nested iCloud folders.
4. Collapse them and immediately navigate elsewhere.
5. Rapidly select different cloud-only files.
6. Verify the inspector does not trigger unnecessary downloads.
7. Download a single file and observe its status update.
8. Remove a local download and observe its status update.
9. Browse cached iCloud directories while offline.
10. Verify every visible row has an appropriate icon.
11. Compare active and inactive windows against Golden Gate Finder.
12. Change the system accent color and Liquid Glass settings.
13. Verify that the application adapts without restarting.
14. Verify drag-and-drop, undo and redo still function.

Do not consider this complete based solely on successful compilation. Provide screenshots and measured performance results.
