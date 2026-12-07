# Swiftty release notes

What changed in each version, newest first. Swiftty shows a version's notes once after
updating to it (and under Help › What's New), the update window shows them before you
install, and they are the text of the GitHub release. A release can't be made for a version
that has no section here.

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
