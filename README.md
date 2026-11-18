# Workbench

The lightest way to run a lot of Claude Code and Codex agents on a Mac.

Run five agents across three repos in a normal terminal and you end up with a pile of windows, never sure which one is waiting on you. Workbench puts each repo in a sidebar and each agent in its own pane, with a dot on every one that tells you whether it's working, done, or needs you. A dozen agents sitting idle should cost your Mac nothing, so that's what it's built for.

## Performance

A native Swift/AppKit app on [Ghostty](https://github.com/ghostty-org/ghostty)'s terminal engine (Zig core, Metal renderer). No Electron, no Node, no bundled browser.

| | |
|---|---|
| App on disk | **44 MB** |
| Resident memory per session process | **≤ 1 MB** |
| Idle wakeups, 9 panes open | **0** |
| Latency the session process adds to a keystroke | **~6 µs** (p50) |

<sub>Measured on an M5 Pro, macOS 27. Wakeups with `top -pid <pid> -c d`; without `-c d`, IDLEW is a running total, not a rate.</sub>

### What we changed

Ghostty's defaults suit one window you're looking at. With a dozen agents open, every pane keeps ticking in the background. Each fix below was measured before and after:

| Change | Before → after | Setup |
|---|---|---|
| Only the pane you're typing in is focused | ~140 → 0.7 wakeups/s | 10 idle panes, app in background |
| No display-link redraws when nothing changed | ~300 → ~44 wakeups/s, 10.5 → 3.2 ms CPU per second | 2 idle visible panes |
| Our own Ghostty build instead of cmux's | 84–183 → 73–78 MB footprint, GPU surfaces 43 → 30 MB | 1 focused idle pane |
| Symbols stripped before signing | −3.4 MB | app bundle |

- **Focus.** libghostty creates every surface focused. Each focused surface runs a 600 ms cursor-blink timer and a 200 ms termios poll, even in a hidden tab. Workbench focuses a surface only when it's the first responder of the key window, the same rule Ghostty.app uses.
- **Redraws.** With `window-vsync` on, Ghostty's display link fires at the display's refresh rate for every visible surface, even when no text changed. It's off in Workbench. CPU and WindowServer load while output streams were unchanged.
- **Engine fork.** The cursor timer runs only while a cursor is actually blinking, and the Metal swap chain holds 2 frames instead of 3.
- **Hidden panes.** Surfaces in other tabs and projects are unrealized. Their renderer and IO threads sit parked in `kevent` until you go back to them.
- **Nothing polls.** No timers tick at idle. Everything happens in response to an event: output, a keystroke, a file change.
- **Glass over static content only.** Liquid Glass panels float over the solid background, never over a terminal, so new output doesn't force a recomposite.
- **Heavy work runs off the main thread, and only on demand.**
  - Transcript search parses in 8 MB chunks, stops at the next chunk once Find closes, and drops the index 60 s later.
  - Agent process scans run once per batch, sharing one 1 s CPU sample.
  - Status bursts rebuild the sidebar and tab bar once per run-loop turn.
  - Layout saves are debounced 500 ms and written atomically on a background queue.
  - File previews in hidden panes don't reparse until shown.
- **Extras cost nothing until used.** Web panes use the system WebKit, only while one is open. The speech helper starts on first use and exits after 5 minutes idle.

### The session process

Each pane's shell belongs to its own helper: about 600 lines of C, a single-threaded `kqueue` loop, blocked in `kevent` when idle. It passes bytes straight through and keeps a 1 MiB ring of recent output, so if the app crashes or restarts, it reattaches with the screen intact. Shells, agents and background jobs keep running the whole time.

## Workbench vs cmux

cmux is the closest thing out there, and also a native Mac app built on Ghostty. Workbench started on cmux's prebuilt Ghostty and moved to its own build (the table above).

- **Leaner engine.** That switch cut an idle focused pane from 84–183 MB to 73–78 MB.
- **Sessions survive without tmux.** cmux keeps shells alive across a crash or quit only if you opt in to running every pane inside tmux or zellij. tmux is a complete second terminal emulator in the data path: every byte an agent prints is parsed into tmux's screen, re-rendered as escape sequences, then parsed again by Ghostty. Workbench's helper is a byte pipe with a replay buffer, on by default, adding ~6 µs.
- **Search that reaches into agents.** cmux's ⌘F searches the terminal buffer. Under Claude Code's fullscreen mode and under Codex, that buffer holds only the visible screen. Workbench searches the agent's JSONL transcript.

## What it does

- **Projects, tabs, splits.** Each repo is a project with its own tabs and split panes. Projects go into workspaces (work, personal, side projects) that you switch between with ⌃1–9.
- **Status you can see at a glance.** Panes, tabs, projects and workspaces each show whether an agent is working, done or waiting on you. A pane keeps showing "working" while subagents or background jobs are still running, so it only says "done" when everything has finished.
- **Sessions that survive.** Each shell lives in its own small helper process. If Workbench crashes or you restart it, your panes come back with their output intact. If you quit and reopen it, each agent picks up its conversation using the command you started it with (`claude --resume …`, `codex resume …`, or your own wrapper). A pane that gets killed restarts itself.
- **Search inside agents.** Claude Code and Codex redraw their history on the screen, which leaves a normal terminal with nothing to search. ⌘F searches the agent's own transcript and scrolls to the match.
- **Read Aloud (experimental).** ⌥⌘S reads the agent's last reply, or the question it's asking you, out loud.
- **Files and pages beside the terminal.** ⌘-click a path an agent printed, even one wrapped across lines, and it opens next to the pane: markdown rendered, code highlighted, updated as the file changes. A localhost URL opens there too. Give a project a dashboard and it gets a toolbar button; Workbench runs the dashboard's server while the page is open.
- **Paste screenshots into agents.** ⌘V with an image on the clipboard sends the image to Claude Code or Codex.
- **Scratch terminal.** ⇧⌘N opens a terminal in your home folder without creating a project.
- **Your setup on every Mac.** Export and import projects, themes and workspace icons, or connect a git repo and the setup syncs between your Macs.
- **Themes.** Built-in Dark and Light that match macOS, plus your own JSON themes. Your Ghostty config still applies.
- **Scriptable.** An agent running in a pane can control the app: split a pane, type into another pane, open a file.

## Build and install

Requires macOS 27+, Xcode with its Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`), zig 0.16 (`brew install zig@0.16`), and Ghostty.app installed (for terminfo).

```sh
scripts/ghosttykit.sh            # builds GhosttyKit.xcframework from our Ghostty fork
scripts/bundle.sh --install      # builds Workbench.app and copies it to /Applications
```

To update, run `scripts/update.sh` (pull, rebuild, install).

## Shortcuts

| | |
|---|---|
| ⌘T / ⌘W / ⇧⌘W | New tab / close pane / close tab |
| ⌘D / ⇧⌘D / ⇧⌘0 | Split right / split down / even out splits |
| ⇧⌘[ ⇧⌘] | Previous / next tab |
| ⌘[ ⌘], ⌥⌘hjkl | Move between panes |
| ⌘1–9, ⌥⌘↑ ⌥⌘↓ | Jump to a project / previous, next project |
| ⌃1–9, ⌃⌘↑ ⌃⌘↓ | Jump to a workspace / previous, next workspace |
| ⌃⌘← ⌃⌘→ | Back / forward |
| ⇧⌘O / ⌥⌘O / ⇧⌘N | Add project / open file / scratch terminal |
| ⌘F / ⌘G / ⌥⌘S | Find / find next / read aloud |
| ⌘B / ⌘K / ⌘= ⌘- ⌘0 | Toggle sidebar / clear / font size |

## Control CLI

Every pane gets `PANE_ID` and `PANE_BIN` in its environment, so an agent can drive the app:

```sh
"$PANE_BIN" list | focus <pane> | split [--down] [cmd] | send <pane> <text> | open <file or url> | add <folder>
```

State lives in `~/Library/Application Support/Workbench/`.
