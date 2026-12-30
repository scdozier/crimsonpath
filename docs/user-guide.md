# CrimsonPath user guide

CrimsonPath runs on Apple silicon Macs with macOS 15 or later. See [Install](../README.md#install) for the preview download, checksum verification, and source-build option. You can run it alongside Finder; it does not change the system's default file browser.

## Browse and organize

- Open a folder from the sidebar or by double-clicking it in the file list. Use the toolbar's view picker to switch between List, Icon, Column, and Gallery. Select a file and press Space to preview it, or use the toolbar search field to switch between name and contents search.
- Start with a copy of a small folder when trying file operations. **Move to Trash** moves files out of their current location; **Free Up Space** also offers cleanup actions that should not be treated as reversible. Review destinations and selected items before confirming.
- To sort Downloads, open **Tidy Downloads**. Review the proposed moves, deselect anything you want to leave in place, then apply the plan. Use Undo to reverse those moves while they are still in the undo history.
- To edit a Markdown or text file, open **Editor** in the sidebar's **Tools** section and choose the file. Markdown can show source and preview side by side. Save changes to existing files explicitly; new drafts are stored in the profile. If the editor reports that a file changed on disk, keep a copy of your edits before reopening the disk version.

## Permissions and local data

Allow access to protected folders only when you want CrimsonPath to browse them. The **Network** view uses macOS local network discovery, and connecting to a server delegates authentication to macOS. Finder tags are file metadata and can outlive an app uninstall. The **AI Agents** view reads local coding-tool session data; it does not upload that data or send prompts.

The default profile is `~/Library/Application Support/CrimsonPath/default`. It contains `crimsonpath.db` and may contain editor drafts. Quit the app before copying the full profile as a backup. Removing the app does not remove the profile; keep it if you want to preserve drafts and settings. If you installed with Homebrew, avoid `--zap` unless you intend to remove that data as well.

For a separate profile or to start in a specific folder, run the installed executable from Terminal:

```bash
/Applications/CrimsonPath.app/Contents/MacOS/CrimsonPath --profile-dir "$HOME/CrimsonPath-test" --root "$HOME/Documents"
```

Replace the executable path if you installed the app somewhere else. Run it with `--help` to list available options. A separate profile isolates settings and drafts, not access to your files.

## Updates

Choose **CrimsonPath → Check for Updates…** to check GitHub Releases for a newer stable version. **Automatically Check for Updates** is off by default. If you turn it on, CrimsonPath checks at most once every 24 hours while it is running. It never downloads or installs an update without asking.

In-app installation requires a Developer ID-signed CrimsonPath app in a location you can write to. If you use a source build or unsigned preview, choose **Open Release Page** and manually install a signed release once to enable future in-app installs. Replacing the app does not remove your profile.

**Install & Restart** uses the normal quit checks. If you have unsaved editor changes or active or queued copies, deal with them first, then choose **Check for Updates…** again to return to the staged update. Quitting normally never installs it.

## Get help

For bugs, include the app version, macOS version, and steps taken. Remove sensitive paths, filenames, and session data from screenshots or logs before sharing them. Report security issues [privately](../SECURITY.md#reporting-a-vulnerability).
