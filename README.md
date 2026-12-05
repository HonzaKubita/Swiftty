<p align="center">
  <img src=".github/icon.png" width="128" height="128" alt="Swiftty icon">
</p>

<h1 align="center">Swiftty</h1>

<p align="center">
  <b>A native Mac terminal with a real text-field prompt and command blocks.</b><br>
  Built in Swift with native macOS controls and Liquid Glass. No text UI: the prompt, completions and status are real, GPU-drawn interface.
</p>

<p align="center">
  <a href="https://github.com/HonzaKubita/Swiftty/releases/latest"><b>Download the latest release</b></a>
</p>

<p align="center">
  <img src=".github/screenshot.png" alt="Swiftty showing command blocks, a failed command, and the native prompt" width="860">
</p>

## Features

- **A prompt that edits like a Mac.** The command line is a real macOS text field: select with the mouse, ⌥/⌘-arrow navigation, undo, Look Up, and dictation all work as they do everywhere else.
- **Command blocks.** Every command becomes its own card with its exit status and how long it took. Output is native, selectable text you can copy, drag, or search, and failed commands are outlined in red.
- **Completions as you type.** After a command, matching files and folders appear right away. <kbd>Tab</kbd> moves through them, <kbd>Return</kbd> uses one, and <kbd>Return</kbd> with nothing picked runs the command. Grey inline suggestions come from your history; <kbd>→</kbd> accepts them.
- **Fast, faithful terminal.** Full-screen programs like `vim`, `htop`, and `less` get a GPU-drawn terminal powered by Ghostty's terminal engine.
- **Local and remote in one window.** Put tabs on this Mac and, over ssh, on a Linux server side by side, with the same prompt, blocks and completions on both. The sidebar groups them by machine.
- **Quick Terminal.** Press a global hotkey from any app for a full-screen terminal on the display under your pointer. Its tabs keep running while it's hidden. Swiftty can even stay out of the Dock when no other window is open.
- **Safari-style tabs** in the toolbar, rename any tab with a double-click.

## Requirements

- macOS 27 or later on a Mac with Apple silicon.
- For the native prompt and command blocks: **zsh** (the macOS default) or **bash 4.4+**. Other shells work as a regular terminal.

## Install

1. Download the zip from the [latest release](https://github.com/HonzaKubita/Swiftty/releases/latest) and unzip it.
2. Move **Swiftty** to your Applications folder and open it.

Swiftty is signed and notarized by Apple, so it opens without warnings. Nothing else needs installing.

### Updates

Swiftty keeps itself up to date: it checks for new versions automatically and installs them for you. You can also choose **Swiftty → Check for Updates…**, or change how updates work in **Settings → General**.

## Using Swiftty

### Shortcuts

| Shortcut | Action |
| --- | --- |
| <kbd>⌘</kbd> <kbd>T</kbd> | New tab |
| <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>T</kbd> | New tab on… (pick the machine) |
| <kbd>⌘</kbd> <kbd>W</kbd> | Close tab |
| <kbd>⌘</kbd> <kbd>N</kbd> | New window |
| <kbd>⌘</kbd> <kbd>1</kbd> … <kbd>9</kbd> | Go to tab |
| <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>[</kbd> / <kbd>]</kbd> | Previous / next tab |
| <kbd>⌘</kbd> <kbd>K</kbd> | Clear the blocks |
| <kbd>⌃</kbd> <kbd>C</kbd> | Stop the running command (or clear the prompt) |
| <kbd>⌃</kbd> <kbd>\`</kbd> | Quick Terminal (change it in Settings) |
| <kbd>⌘</kbd> <kbd>,</kbd> | Settings |

In the prompt, <kbd>⇧</kbd> <kbd>Return</kbd> adds a new line, <kbd>↑</kbd> / <kbd>↓</kbd> browse your history, and <kbd>Esc</kbd> hides the completions.

### Other machines

Tabs can run on other machines over ssh, with your keys and `~/.ssh/config`. Nothing needs installing there:
Swiftty sets up its prompt, blocks and completions when a tab opens.

- Hosts named in `~/.ssh/config` are listed already.
- To add another, open the **Hosts** menu at the bottom of the sidebar and choose **Add Host…**, then enter `you@devbox`.

Press <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>T</kbd> to pick the machine for a new tab, or use the **+** next to a machine's name in the sidebar.
The first tab on a host signs in as ssh normally does (password, key passphrase, host key question); further tabs
reuse that connection and open at once.

Shells belong to their tab: closing a tab, a window, or Swiftty ends them. Swiftty asks first when a command is still running.

### Shell integration

To draw its prompt and blocks, Swiftty starts your shell with a small integration script. It's written to `~/.cache/swiftty/shell` on the machine the shell runs on (this Mac, or the one you ssh to) and loads your usual `.zshrc` / `.bashrc` first, so your setup keeps working. Your shell's own prompt is hidden while Swiftty's is shown.

## Plugins

Completions and the status pills above the prompt come from plugins: **Git** (current branch, branch and
remote completion), **Conda** (active environment, environment names for `conda`, `mamba` and `micromamba`),
and the basics. Switch them on and off in Settings › Plugins.

Want completions or a pill for your favourite tool? Write your own as a small JSON file and drop it into
Swiftty's Plugins folder (Settings › Plugins › Open Plugins Folder) — no rebuilding.
[PLUGINS.md](PLUGINS.md) explains how.

## License

Swiftty is available under the [MIT License](LICENSE).

## Acknowledgements

- [Ghostty](https://ghostty.org)'s libghostty-vt is the terminal engine, and [Sparkle](https://sparkle-project.org) delivers updates. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
