<p align="center">
  <img src="macos/Assets.xcassets/AppIconImage.imageset/macOS-AppIcon-256px-128pt@2x.png" alt="Wisp" width="128">
</p>

<h1 align="center">Wisp</h1>

<p align="center">
  A fast, native macOS terminal with vertical tabs, workspaces and an eye on your coding agents.
</p>

---

## Features

**Tabs, the way a browser does them**

- **Vertical tab sidebar**: pin it, collapse it with <kbd>⌘E</kbd>, or let it slide in when the
  mouse touches the left edge. Resize it by dragging its edge. Switch to horizontal tabs from the
  tab menu at any time.
- **Pinned tabs** as tiles at the top, shared by every workspace.
- **Tab groups**: named, colored groups that collapse under their label.
- **Workspaces** with emoji or SF Symbol icons; <kbd>⇧⌘1</kbd>…<kbd>⇧⌘9</kbd> switch between them.
- **Rename in place** by double-clicking a tab, color tabs, drag to reorder, search across
  workspaces, preview a tab's text by hovering it.
- **Unload tabs** you're not using, by hand or automatically after a while. They reopen in the same
  folders and splits.
- **Layouts**: save a workspace's tabs and splits to `~/.config/ghostty/tab-layouts.json`, add a
  command to run per pane, and reopen it in one click.
- **Recently Closed** (in the workspace **+** menu): reopen tabs you closed, or that closed because
  their programs exited or were killed, in their folders, splits, workspace and group. Tabs that
  were running Claude Code come back resuming the same session (`claude --resume`). Tabs that closed
  together reopen together, and the tabs open when Wisp crashed are offered after the next launch.

**Knowing what's going on**

- Each tab shows its folder, git branch and how long its command has been running.
- Tabs that rang the bell, failed, or finished a long command while you were away get a red dot;
  <kbd>⌘J</kbd> jumps to the next one.
- **Agent Monitor** (<kbd>⇧⌘A</kbd>) lists every split running Claude Code, Codex, Gemini or Aider
  with whether it's working, waiting for you or idle, how full its context is (an estimate) and the
  Claude Code tokens used today. Read from Claude Code's files on your Mac, nothing is sent.
- **Keep Awake** (Window menu) keeps the Mac from sleeping while agents work, while agents or
  commands run, or until you turn it off. A pill in the titlebar shows when it does.
- **Scheduled Runs** (Window menu) runs a saved command or Claude prompt in a tab, on the days and
  time you pick or every so often. A run never starts while the last one is still going, and one
  missed while the Mac slept is skipped unless you choose otherwise.
- **Share a selection** as Markdown or as an image, or ask Claude, Claude Code, Codex or Gemini
  about it in a new split.

**Comfortable**

- **Settings** (<kbd>⌘,</kbd>) for fonts, themes, background, padding, cursor, tabs, keyboard
  shortcuts and the quick terminal. Your config file is never rewritten.
- **Quick terminal** on a global shortcut, sized and placed as you like.
- **In-app updates**: Wisp tells you when there's something new and rebuilds itself.

## Privacy

Drafting a commit message in a SuperNode Changes node runs your own `claude` command, only when you
click the button. It sends the staged diff and the last 10 commit subjects to Claude, and asks first
when the diff looks like it has a password, a key or a `.env` file in it.

Wisp sends anonymous usage data to [Pulse](https://pulse.vuhpquang.com), the developer's own
analytics service: launches, updates, crashes (the error type and the function that crashed),
how many tabs closed at once because their programs were killed, and which Wisp features are
opened. It comes with a random install ID, the Wisp and macOS versions and the Mac model. It never
includes commands, folders, file names or anything shown in a terminal; the server estimates the
city from the IP address and doesn't store the address. Turn it off in **Settings → Privacy →
Share anonymous usage data**. Details: [vuhpquang.com/privacy](https://vuhpquang.com/privacy).

## Install

Download the latest `Wisp-x.y.z.zip` from [Releases](../../releases), unzip it and move
`Wisp.app` to `/Applications`. It is signed locally, not notarized: the first time, right-click it
and choose **Open**.

### Build from source

You need Xcode and [Zig](https://ziglang.org) 0.17 (`brew install zig`).

```sh
git clone https://github.com/vuhpquang/wisp.git
cd wisp
scripts/setup-wisp-signing.sh   # once: keeps macOS permissions across updates
scripts/install-wisp.sh         # builds and installs /Applications/Wisp.app
```

After that, Wisp updates itself from this checkout: when `main` has new commits, the tab sidebar
shows an **Update** button.

## Configuration

Wisp reads the standard config file at `~/.config/ghostty/config` (or
`~/Library/Application Support/com.mitchellh.ghostty/config.ghostty`). Changes made in the Settings
window go to `~/Library/Application Support/Wisp/settings.ghostty`, which is loaded after your
config. **Open Config File** in Settings opens your config.

Shortcuts you might want to change, in Settings > Keyboard or in the config:

| Shortcut | Action |
| --- | --- |
| <kbd>⌘E</kbd> | Pin or collapse the tab sidebar (`toggle_tab_sidebar`) |
| <kbd>⇧⌘1</kbd>…<kbd>⇧⌘9</kbd> | Switch workspace (`goto_workspace:N`) |
| <kbd>⌘J</kbd> | Next tab needing attention (`goto_attention_tab`) |
| <kbd>⇧⌘A</kbd> | Agent Monitor |
| <kbd>⌘,</kbd> | Settings |

## Releasing

```sh
scripts/release-wisp.sh 0.2.0
```

builds the app, tags `wisp-v0.2.0` and publishes a GitHub release with the changes since the last
one. Then it deletes the local build and its cache, so the next build starts from scratch.

## License

MIT. See [LICENSE](LICENSE).
