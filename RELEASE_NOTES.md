# Swiftty release notes

What changed in each version, newest first. Swiftty shows a version's notes once after
updating to it (and under Help › What's New), the update window shows them before you
install, and they are the text of the GitHub release. A release can't be made for a version
that has no section here.

## Unreleased

### New

- **Programs can use the mouse.** A program that asks for it (GitHub Copilot CLI, `vim` with `mouse=a`, `htop`) now gets your clicks, drags and scrolling: click in its prompt to put the caret there, or drag over its text to select it its own way.
- **Select text while a program runs.** Drag over a running program's output and press ⌘C. A double click selects a word, a triple click a line, and ⌥ held while you drag a block of columns. When the program uses the mouse itself, hold ⇧ to select in Swiftty instead.
- **Links behind text open.** A program can put a web address behind a label ("Open in browser"): a click opens it, while the program runs and in its finished block. Rest the pointer on a link to see where it goes. One whose text is a different web address than the one behind it opens only with ⌘-click.

### Changed

- **⌘-click opens a link while the program uses the mouse.** A plain click there is the program's.

## 0.11.0

### New

- **Choose Swiftty's icons.** Settings › Icons has five Dock icons (Classic, Dark, Light, Blueprint and Phosphor) and five menu bar icons (Chevron, Outline, Prompt, Badge and Window). The Dock shows your choice while Swiftty is running; Finder, and the Dock while it isn't, keep the classic icon.

## 0.10.0

### New

- **`exit --remove-backend` takes Swiftty's backend off a server.** In a tab on a server, it removes the backend Swiftty installed there and closes the tab. Other tabs on that server keep running, and the next time you connect Swiftty asks about installing it again.
- **⌘B opens the file browser.** Shell › Browse Files shows the tab's folder, as `browse` and a click on the folder pill do; ⌘B again closes it. The shortcut can be changed in Settings › Shortcuts.

## 0.9.2

### Changed

- **⌃Tab shows the next tab, and ⌃⇧Tab the previous one.** They take the place of ⇧⌘] and ⇧⌘[, which you can give back to the two commands in Settings › Shortcuts.

### Fixed

- **A shortcut made with ⌃ works while a program is running.** A menu command given a shortcut such as ⌃J did nothing then: the key went to the program instead. Every other ⌃ key (⌃C, ⌃D…) still goes to the program.

## 0.9.1

### Fixed

- **The tabs stay along the top in full screen.** They used to disappear behind an empty bar there. The window's buttons now come down with the menu bar when the pointer is at the top of the screen, the sidebar's button is at the left end of the tabs, and the sidebar's list starts at the top of the screen.
- **The new-tab button takes a click anywhere on it.** Only the plus itself did.

## 0.9.0

### New

- **Swiftty runs on macOS 26.** It needed macOS 27 before; now macOS 26 Tahoe or later will do. Thanks to Aidan Gibson for finding that it works there.

### Changed

- **Each host keeps its own command history.** Older commands in the completion list and the history list are the ones run on that machine, and they are kept between launches. (History used to be one list for every tab, started from this Mac's zsh or bash history, so a server suggested commands run on another machine.) Swiftty no longer reads zsh's or bash's history files.

## 0.8.0

### New

- **Swiftty lives in the menu bar.** It keeps running after its last window closes, with an item in the menu bar (the arrow of its icon) that opens a new window, shows the Quick Terminal, opens Settings and quits Swiftty, so the Quick Terminal's hotkey always works.
- **Start at login.** Settings › General › When you log in: Don't start Swiftty (as before), Only the menu bar (no window, just the menu bar item and the Quick Terminal's hotkey), or Open a window. Swiftty appears in System Settings › General › Login Items, where it can be turned off too.

### Changed

- **Hide the Dock icon when no window is open** is in Settings › General, and works with the Quick Terminal off too: the menu bar item is the way back.
- **Swiftty says when macOS keeps it off the local network.** macOS lets an app reach machines on the local network only once you allow it, and until then ssh only says "No route to host". When that is why a host can't be reached, Swiftty says so and where in System Settings to allow it.

### Fixed

- **A tab that can't reach its host says why.** When ssh can't connect, the tab stays the host's and says why in place of the prompt, as a tab whose connection ended does. (It used to turn into a tab of this Mac while still listed under the host, so a command typed there ran on this Mac.)
- **Showing the Quick Terminal no longer quits Swiftty.** Its panel could keep growing by the menu bar's height until the app stopped.

## 0.7.0

### New

- **Swiftty has its own list of hosts.** The Hosts menu, the ⇧⌘T picker and Settings offer This Mac and the hosts you have added, no longer every entry of your ssh config: an alias that is only there for git stays out. **Add Host** offers the entries of your ssh config that are not on the list yet, or takes a new host's address and writes its entry into `~/.ssh/swiftty_config`, which `~/.ssh/config` includes by one line at its top (the rest of the file is left as it is).
- **A host you only have a password for.** Give Add Host the password and Swiftty makes a key for the host, installs it there, checks that it signs in and names it in the host's entry; from then on the host connects without a password. A server this Mac has not seen is trusted only after you have agreed to its fingerprint.
- **Connect Once.** The Hosts menu, the picker's second row and the Add Host sheet open a tab on a host without adding it to the list, with a key or with a password.
- **`ssh host` opens a tab.** On a tab of this Mac, `ssh host` (with or without `-p`) opens the sheet that connects, and the host gets a tab of its own. ⇧Return, or Use ssh Here in the sheet, runs the ssh program in the tab instead, and any other ssh line is the program's as before.
- **Shortcuts can be changed.** Settings › Shortcuts lists the commands of the File, Shell, Tabs and Panes menus: click one and press the keys it should have, or Delete to leave it without any. A shortcut another command has is taken from that command, and the pane says so. A changed row can be reset, and so can all of them. The menus, the tooltips and the prompt's hint show the shortcut in use.
- **Older commands come up in a list.** ↑ at the prompt shows the commands you have run in the list completions come up in, oldest first: ↑ and ↓ go through them, Return runs the one on the line, a click puts a row's command on the line, and Escape brings back what you were typing.

### Changed

- **The list of hosts starts empty.** Hosts from your ssh config are no longer listed by themselves, and hosts added by hand in an earlier version are not carried over: add the ones you use with Add Host (Settings › Hosts, or the Hosts menu).
- A listed host whose ssh config entry is gone stays in Settings, marked, and is offered nowhere else. Removing a host Swiftty wrote asks whether its entry and its key go too.

## 0.6.0

### New

- **A running command can be minimised.** A web server, a port forward, anything that only has to keep running: press ⇧⌘M (Shell › Minimise Program, or the Minimise button beside Stop) and it becomes a chip above the prompt, which is free for the next command. A click on the chip shows the program's terminal, where you can type into it, stop it or kill it. A chip turns green or red when its program ends, and keeps what it printed until you remove it.
- **Restore brings it back.** From the chip's terminal or its right-click menu, a minimised program is the tab's running command again, with everything it printed, and ends as an ordinary block.
- **Chips can be renamed.** Rename… in a chip's right-click menu; an empty name shows the command again.
- **Web addresses in output are links.** A click on an `http://` or `https://` address opens it in your browser, in a finished block and while the program is still running (also when the address is too long for one row).
- **A server's localhost, in this Mac's browser.** On a tab that runs on a server, a click on a link to `localhost` asks whether to forward the port: Swiftty then listens on this Mac (on the same port when it is free) and carries each connection to the server's port over the tab's own connection, without `ssh -L`. The forward is a chip above the prompt, with Open and Stop Forwarding, and ends with the tab. A right click on any link on a server offers **Open Link Through** the server, for addresses only the server can reach. (Not for `https` links to other machines: the browser would refuse their certificate.)

### Changed

- Stop and Kill are capsule buttons.
- Closing a tab asks first while a minimised program still runs in it, as it does for a running command.

## 0.5.2

### New

- **Split a tab into panes.** ⌘D puts another shell to the right, ⇧⌘D below, and with ⌥ held to the left or above; each pane can be split again. ⌥⌘ with an arrow goes to the pane on that side, ⌃⌘ with an arrow moves the divider (or drag it; a double click centres it), and ⌘W closes the pane that has the keyboard. A click into a pane gives it the keyboard.
- **A file can stay open beside your terminal.** `view` and `edit` now show the file in the pane's place, not floating over it: split the tab, and the file is up in one pane while you work in the other. In the file browser, ⇧Return (or a right click) opens a file in a split of its own, which goes again when you close the file.
- **A menu on every block.** The ••• button at a block's top right copies its command or its output, finds in its output, shows all of it, or runs it again. A right click on a block offers the same, and Shell › Find in the Last Output (⇧⌘F) finds without the mouse.
- **A right click in a pane** splits it to any side, shows its variables, clears it, or closes it.
- **Tab goes through the file browser's rows**, and round again at the end; ⇧Tab goes back.
- **A tab can have an icon.** Choose Icon… in a tab's right-click menu (or Tabs › Choose Tab Icon…, ⇧⌘I) opens a picker of symbols; the icon shows in the sidebar and along the top. **Tabs › Rename Tab… (⇧⌘R)** renames the selected tab without the mouse.
- **The tabs along the top can be hidden**, for working with the sidebar alone: Tabs › Show Tab Bar, or Settings.
- **Tabs can be dragged.** Drag a tab along the top or in the sidebar to put it somewhere else among its machine's tabs, or into another window: it moves there with everything that runs in it.
- **A right click on a tab along the top** opens the tab's menu, as in the sidebar. **A right click on the sidebar** offers New Tab and New Tab on….

### Fixed

- **The tabs along the top stay when the sidebar is opened or closed.** They could vanish into the toolbar's » menu and not come back. The tabs are now in a bar of Swiftty's own at the window's top edge, not in the system's toolbar.
- **The list follows new commands again after you scroll.** Once you had scrolled up and back down, new blocks appeared below the edge. The list now stays at its end whenever it is there, and a command you run brings it back to the end from wherever you had scrolled.
- **No stub of a scroll bar in an empty tab.** A small piece of the scroll bar could sit just above the prompt before there was anything to scroll.
- **The list follows a finished command at once.** When a command ended, the list could sit a little short of its end for a moment before catching up.
- **The keyboard is where you expect it.** After a command or a full-screen program ended, or after a file, the file browser, the variables list or the host picker was closed, typing could go nowhere, or to a finished block. The prompt, the running program and whatever is open over the tab now each take the keyboard when it is their turn.
- **The variables list and the host picker are ready to type in every time.** Opened a second time, their filter field could come up without the keyboard, and Escape would not close them.
- **A table opened with `view` has the keys at once.** The arrow keys and ⌘C work in a CSV file as soon as it is shown.
- **The prompt keeps what you typed when you switch tabs.** A half-typed command, the place of the caret and undo are still there when you come back.
- **↑ goes back through the whole history.** It stopped at the most recent command.
- **A long command can be scrolled.** A prompt of more lines than fit in it scrolls, instead of hiding the lines past its edge.
- **Renaming a tab takes the keyboard, and gives it back.** The name field is ready to type in when it appears, and when you are done the prompt (or the running program) has the keys again.
- **A command that was running when the connection ended keeps its output.** What it had printed stays as a block, and a full-screen program no longer leaves its last screen frozen in the tab.
- **A file that can't be brought over from a server says why.** The viewer used to guess that the connection was gone.

### Changed

- The file browser no longer takes the shell along as you click through folders. **Go Here** (⌥Return) makes the folder you are looking at the shell's folder.
- The block list has no scroll bar for now. The system's bar takes room of its own when a mouse is plugged in, which made the blocks change width; scrolling itself works as before.
- The prompt's keys go through the system's text input: Return, Tab, Escape and the arrows follow your own key bindings if you have any, and an input method that is composing gets them first. ⌃C and ⌃U empty the line as an edit that ⌘Z takes back.
- Running a block's command again, or clicking a pill, leaves what you were typing in the prompt.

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
