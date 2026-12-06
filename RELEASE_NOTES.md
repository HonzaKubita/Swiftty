# Swiftty release notes

What changed in each version, newest first. Swiftty shows a version's notes once after
updating to it (and under Help › What's New), the update window shows them before you
install, and they are the text of the GitHub release. A release can't be made for a version
that has no section here.

## 0.5.1

### Fixed

- **The prompt and the blocks keep their width.** With a mouse plugged in (or scroll bars set to always show), the blocks got narrower the moment they outgrew the window, and the prompt jumped after them. The scroll bar now sits over the list and takes no room.

## 0.5.0

### Fixed

- **The prompt lines up with the blocks.** With scroll bars set to always show, the prompt was wider than the blocks and covered the bottom of the scroll bar. It now ends where the blocks end.
- **The list stays at the bottom when a command ends.** Stopping a command that had printed a lot could leave the list scrolled part of the way up.

## 0.4.0

Swiftty is now a shell of its own. No zsh or bash runs behind a tab.

### New

- **Swiftty runs your commands itself.** It reads the line, finds the program and starts it directly. The prompt shows how a line will run before you press Return.
- **Its own startup file.** A tab's `PATH`, variables and aliases come from `~/.swifttyrc`. Swiftty offers to bring your zsh or bash setup over, shows you the result, and saves it when you say so (also under **Shell › Startup File…**).
- **`edit` and `view`.** `edit notes.txt` opens a file in a built-in text editor. `view photo.jpg` shows images, film and sound, PDFs and office documents; Markdown as a formatted page; CSV as a table. Both work in tabs on servers.
- **A file browser.** Click the folder pill above the prompt (or type `browse`) to click through folders like in Finder: a folder takes the tab there, a file opens in the viewer, and the path along the bottom jumps back up.
- **⌥Tab picks what a name means.** When a name is an alias, one of Swiftty's own commands and a program at once (or several programs), the prompt says which will run and ⌥Tab moves to the next.
- **Plugins are small programs.** A plugin is a JavaScript file that listens to what happens in tabs and can run programs, read files and use the network. Git, Conda and the folder pill are plugins like any other; **Settings › Plugins** lists what is installed and what the plugin repository has, with updates.
- **Stop and Kill.** ⌘. asks the running program to end, ⌥⌘. ends it at once.
- **Servers share one connection.** Every tab on a server uses the same connection, so new tabs there open at once and there is no limit of ten.

### Changed

- Pipes, redirection and loops are still handed to zsh (or bash), which now starts bare: it does not read your `.zshrc`.
- Shell functions (`nvm`, `conda activate`) are not known yet.
- A script without a `#!` line is no longer guessed to be a shell script: start it with `sh script`.
- Plugins written as JSON files for earlier versions no longer load; the ones in the plugin repository have been rewritten.
