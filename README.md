<p align="center">
  <img src=".github/icon.png" width="128" height="128" alt="Swiftty icon">
</p>

<h1 align="center">Swiftty</h1>

<p align="center">
  <b>A native Mac terminal that is its own shell.</b><br>
  Built in Swift with native macOS controls and Liquid Glass. No text UI: the prompt, completions and status are real, GPU-drawn interface, and there is no zsh or bash drawing a prompt underneath.
</p>

<p align="center">
  <a href="https://github.com/HonzaKubita/Swiftty/releases/latest"><b>Download the latest release</b></a>
</p>

<p align="center">
  <img src=".github/screenshot.png" alt="Swiftty showing command blocks, a failed command, and the native prompt" width="860">
</p>

> [!NOTE]
> This page describes `main`, which is ahead of the latest release. Release 0.3.0 is an earlier design built on
> the Rex server; its code lives on the [`legacy-rex`](https://github.com/HonzaKubita/Swiftty/tree/legacy-rex) branch.
> To try what is described here, [build it yourself](#building-from-source).

## Features

- **A prompt that edits like a Mac.** The command line is a real macOS text field: select with the mouse, ⌥/⌘-arrow navigation, undo, Look Up, and dictation all work as they do everywhere else.
- **Swiftty runs your commands itself.** It reads the line, finds the program and starts it directly. There is no shell process behind a tab; Swiftty keeps the folder and the variables.
- **You see how a line will run before you run it.** As you type, the prompt colors the command and says what will happen: the program's full path, "Change folder", "Runs in zsh: a pipe", or in red that there is no such program. A line that can't run stays in the prompt instead of printing an error.
- **Its own startup file.** A tab's variables, `PATH` and aliases come from `~/.swifttyrc`, not from `.zshrc` or `.bashrc`. On first launch Swiftty offers to bring your zsh or bash setup over, shows you the result and saves it when you say so.
- **A real shell only when a line needs one.** Pipes, redirection and loops are handed to zsh (or bash) with the tab's folder, variables and aliases, and what changes there comes back to the tab. That shell starts bare: it reads none of its own startup files. <kbd>⌘</kbd> <kbd>Return</kbd> runs any line that way.
- **Command blocks.** Every command becomes its own card with its exit status and how long it took. Output is native, selectable text you can copy, drag, or search, and failed commands are outlined in red. Swiftty's own commands (`cd`, `export`) answer in one line instead of printing text.
- **Long output stays manageable.** A block shows the end of a long output; **Show All** (<kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>O</kbd> for the last command) opens all of it, up to 50,000 lines, in a scrolling view with Find.
- **Hints for what comes next.** As you type a command, its arguments appear above the command line as chips: the ones you have filled in show their value, the one you are on is lit with a line saying what it is, and the ones to come are outlined.
- **Completions as you type.** After a command, matching files and folders appear right away. <kbd>Tab</kbd> moves through them, <kbd>Return</kbd> uses one, and <kbd>Return</kbd> with nothing picked runs the command. Grey inline suggestions come from your history; <kbd>→</kbd> accepts them.
- **Pick what a name means.** When your PATH holds two `python3`, or a name is both Swiftty's own command and a program (`view`), the prompt shows which one will run, and <kbd>⌥</kbd> <kbd>Tab</kbd> switches to the next for that tab.
- **Variables as a list.** <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>E</kbd> shows the tab's environment in a filterable list; <kbd>Return</kbd> edits one in the prompt.
- **Fast, faithful terminal.** Full-screen programs like `vim`, `htop`, and `less` get a GPU-drawn terminal powered by Ghostty's terminal engine.
- **The same on your servers.** Over ssh, Swiftty can put its small backend on a Linux or macOS server, and tabs there get the same prompt, blocks and completions. The sidebar groups tabs by machine.
- **Quick Terminal.** Press a global hotkey from any app for a full-screen terminal on the display under your pointer. Its tabs keep running while it's hidden. Swiftty can even stay out of the Dock when no other window is open.
- **Safari-style tabs** in the toolbar, rename any tab with a double-click.

## Requirements

- macOS 27 or later on a Mac with Apple silicon.
- No shell setup. zsh (the macOS default) is used for the lines Swiftty hands over, and bash where there is no zsh.
- For tabs on a server: ssh access to a Linux or macOS machine, Intel or ARM. Other systems work as plain ssh.

## Install

1. Download the disk image from [swiftty.sh](https://swiftty.sh) or the [latest release](https://github.com/HonzaKubita/Swiftty/releases/latest) and open it.
2. Drag **Swiftty** to Applications and open it.

Releases are signed and notarized by Apple, so they open without warnings. Nothing else needs installing.

### Updates

Swiftty keeps itself up to date: it checks for new versions automatically and installs them for you. You can also choose **Swiftty → Check for Updates…**, or change how updates work in **Settings → General**.

## Using Swiftty

### Shortcuts

| Shortcut | Action |
| --- | --- |
| <kbd>Return</kbd> | Run the line |
| <kbd>⌘</kbd> <kbd>Return</kbd> | Run the line in zsh |
| <kbd>⌥</kbd> <kbd>Tab</kbd> | Use the next thing the command's name means (alias, Swiftty's own, each program) |
| <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>E</kbd> | Show the tab's variables |
| <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>O</kbd> | Show all of the last command's output |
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

### How a line runs

Swiftty's own command language is small on purpose:

| You type | What happens |
| --- | --- |
| `git status`, `./build.sh --fast` | The program starts directly, with its arguments. |
| `"two words"`, `'as is'`, `a\ b` | Quotes and backslashes group words. |
| `$HOME`, `${NAME}`, `$?`, `~` | Variables, the last exit code and the home folder are filled in. |
| `*.log`, `file?.txt` | File names are matched. |
| `NAME=value command` | The variable is set for that one command. `NAME=value` alone sets it for the tab. |
| `cd`, `export`, `unset`, `alias`, `unalias`, `clear`, `exit` | Swiftty does these itself. A folder's path by itself goes there. |
| `edit notes.txt` | Opens the file in Swiftty's own editor, over the tab: <kbd>⌘</kbd> <kbd>S</kbd> saves, <kbd>⌘</kbd> <kbd>F</kbd> finds, <kbd>Esc</kbd> closes. A file that isn't there yet is made when you save. |
| `browse` | Opens the file browser on the tab's folder (a click on the folder pill does the same): click a folder to go there, and the tab goes along; click a file to see it in the viewer. The way to the folder is along the bottom, each step a click away. |
| `view photo.jpg` | Shows a file in Swiftty's own viewer: images, film and sound, PDFs and office documents; Markdown as a formatted page; CSV as a table you can sort; other text as text. A text file can be switched to the editor and back. |
| `ll`, `gst` | Your aliases (from `~/.swifttyrc`, or made with `alias`) are expanded. |
| <kbd>⌥</kbd> <kbd>Tab</kbd> | When a name means several things (an alias, Swiftty's own command, programs of that name in different folders), the prompt says which one will run, and <kbd>⌥</kbd> <kbd>Tab</kbd> moves to the next. The choice stays for the tab. |
| `ls \| wc -l`, `make && make test`, `cmd > file`, `$(…)`, `for …`, `source …` | The whole line runs in zsh, marked with a **zsh** badge. |

When a line runs in zsh, it starts with the tab's folder, variables and aliases, and when it ends, zsh's folder and
variables come back. So `cd build && export CC=clang` changes the tab as you would expect. zsh starts bare for
such a line: your `.zshrc` is not read.

### The startup file

`~/.swifttyrc` is read when a tab opens, on the machine the tab is on (a server has its own). It is written in
Swiftty's own command language, and no shell is started to read it:

```sh
# a comment
export PATH=/opt/homebrew/bin:~/bin:$PATH
export EDITOR=nvim
alias ll='ls -alF'
unset SOMETHING
```

Before the file, a tab has what the machine itself sets up (`/etc/paths` and `/etc/paths.d` on a Mac,
`/etc/environment` on Linux). **Shell › Startup File…** opens the file of the current tab's machine, and can
bring your zsh or bash setup over: Swiftty starts that shell once, when you ask, and writes what it set up
(folders added to the `PATH`, variables, aliases) as lines you can read before saving.

Some things a shell does are not there yet: shell functions (`nvm`, `conda activate`) are not known, there is no
<kbd>⌃</kbd> <kbd>Z</kbd> and no background jobs outside a zsh line, a zsh line that ends in `exit` does not hand
its changes back, and a script without a `#!` line is not guessed to be a shell script (start it with
`sh script`).

### Other machines

Tabs can run on other machines over ssh, with your keys and `~/.ssh/config`.

- Hosts named in `~/.ssh/config` are listed already.
- To add another, open the **Hosts** menu at the bottom of the sidebar and choose **Add Host…**, then enter `you@devbox`.

Press <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>T</kbd> to pick the machine for a new tab, or use the **+** next to a machine's name in the sidebar.

The first time you open a tab on a host:

1. ssh connects in the tab, so passwords, key passphrases and host-key questions work as they always do.
2. Swiftty checks what the machine is and asks whether it may install its backend there. <kbd>Return</kbd> installs, <kbd>Esc</kbd> declines.
3. Installing copies one file of about 3 MB to `~/.local/share/swiftty/` on the server, over the same ssh connection. Nothing else is changed, nothing keeps running when no tab uses it, and deleting that folder removes it.

From then on, tabs on that host open straight into Swiftty's prompt and reuse the connection. If you decline, or the
machine is not Linux or macOS on Intel or ARM, the tab is plain ssh with the server's own shell.

> [!WARNING]
> Tabs on servers are new. They have been tried against a stand-in on a Mac, not yet against real servers.

Programs belong to their tab: closing a tab, a window, or Swiftty ends them. Swiftty asks first when a command is still running.

## How it is built

Swiftty is two programs:

- **The app** (Swift, in `Sources/`) draws everything and takes your typing.
- **The backend** (Go, in `backend/`) is the shell: it keeps a tab's folder and variables, reads command lines,
  starts programs on pseudo-terminals, hands lines to zsh, and lists files for completion.

Each tab has its own backend. On this Mac it is a child process of the app; on a server it is started through ssh.
Each command gets a terminal of its own (Ghostty's engine), shown live while the program runs and read as text into
the command's block when it ends, so nothing one program does to its terminal reaches the next.
Either way the two talk over the backend's standard input and output, in small length-prefixed messages described
at the top of [`backend/main.go`](backend/main.go).

### Building from source

You need Xcode 27, [Zig](https://ziglang.org) (for Ghostty's terminal engine) and [Go](https://go.dev) (for the backend):

```bash
brew install zig go
scripts/build-ghostty.sh     # once: fetches and builds libghostty-vt
scripts/bundle.sh release    # builds the backend and the app into build/Swiftty.app
```

`swift test` runs the app's tests (run `scripts/build-backend.sh` first; two of them talk to a real backend),
and `go test ./...` in `backend/` runs the backend's.

## Plugins

Completions, the argument hints and the status pills above the command line come from plugins. Every plugin
lives in the [swiftty-plugins](https://github.com/HonzaKubita/swiftty-plugins) repository; nothing is built
into the app. A new install starts with three of them: the basics (folder and exit status), **Git** (current
branch, branch and remote completion) and **Conda** (active environment, environment names). **Settings ›
Plugins** lists what is installed and what the repository has besides (Homebrew, Cargo, Docker, make, npm,
Python venv), with **Install** and **Update** a click away.

Want one for your favourite tool? A plugin is a small JavaScript file that works like an editor extension: it
subscribes to what happens in tabs, can run programs and read files on the tab's machine, and says what to
show. Drop your own into Swiftty's Plugins folder
(Settings › Plugins › Open Plugins Folder) — no rebuilding — or send it to the repository for everyone.
[PLUGINS.md](PLUGINS.md) explains how, and the repository's
[AGENTS.md](https://github.com/HonzaKubita/swiftty-plugins/blob/main/AGENTS.md) is written so a coding agent can write one for you.

## License

Swiftty is available under the [MIT License](LICENSE).

## Acknowledgements

- [Ghostty](https://ghostty.org)'s libghostty-vt is the terminal engine, [Sparkle](https://sparkle-project.org) delivers updates, and the backend is built with [Go](https://go.dev). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
