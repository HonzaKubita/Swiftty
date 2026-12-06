# Writing a Swiftty plugin

A plugin teaches Swiftty about one tool, or adds something of its own. It is one JavaScript file that works
much like an editor extension: Swiftty switches it on, it subscribes to what happens in tabs, and it says
what it wants shown.

| A plugin can | With |
|---|---|
| Complete a command's subcommands, options and argument values, and say what each argument is | `commands` |
| Hear when a tab opens, changes folder, runs a command, waits for the next one | `swiftty.on(event, handler)` |
| Show status pills above a tab's prompt, at any time | `tab.setPills([...])` |
| Run programs and read and write files on the tab's machine (this Mac or a server) | `tab.run`, `tab.read`, `tab.write`, `tab.list` |
| Put text into the command line, or run a line | `tab.insert`, `tab.submit` |
| Use the network, timers, and keep small values between launches | `swiftty.fetch`, `setInterval`, `swiftty.storage` |

Every plugin lives in the [swiftty-plugins](https://github.com/HonzaKubita/swiftty-plugins) repository,
including the ones a new install starts with (the folder pill, git, conda): nothing is built into the app.
They are the best examples to copy from, and the repository's `swiftty.d.ts` is the exact reference for
everything below (use it for editor help, or to write a plugin in TypeScript).

> **Just want one that exists?** Open **Settings › Plugins**: installed plugins and the ones the repository
> has besides are in one list, with **Install** and **Update** buttons.

## Getting started

1. Open **Settings › Plugins** and click **Open Plugins Folder**
   (`~/Library/Application Support/Swiftty/Plugins`).
2. Put a `.js` file there. **Add Example** writes `example.js`, a small working plugin to start from.
3. Click **Reload**. It works at once, in every open tab.

If a file has a mistake, Settings shows it with what's wrong and on which line. A plugin that fails while it
runs shows the error under its name there. `console.log` writes to the Mac's unified log, as do those
errors: see them in Console.app (filter by the subsystem `io.github.honzakubita.Swiftty`), or in a terminal with
`log stream --predicate 'subsystem == "io.github.honzakubita.Swiftty" AND category == "plugins"'`.

```js
swiftty.plugin({
  id: "npm",                       // lowercase letters, digits, - or _; the file is <id>.js
  name: "npm",
  summary: "Shows when a folder is an npm project and completes its scripts.",
  symbol: "shippingbox",           // an SF Symbol

  activate() {
    swiftty.on("prompt", async tab => {
      const text = await tab.read("package.json");
      const project = text ? JSON.parse(text) : null;
      tab.scripts = project ? project.scripts || {} : {};
      tab.setPills(project ? [{ text: project.name, tint: "red" }] : []);
    });
  },

  commands: [{
    name: "npm", summary: "Node package manager",
    subcommands: [
      { name: "run", summary: "Run a script",
        arguments: [({ tab }) => Object.keys(tab.scripts || {})],
        hints: [{ name: "script", summary: "A script from package.json" }] },
    ],
  }],
});
```

A file calls `swiftty.plugin({ … })` exactly once. Everything else in the file is ordinary JavaScript.

| | |
|---|---|
| `id` | Required. Also the prefix of the plugin's pill ids. |
| `name`, `summary`, `symbol` | Shown in Settings |
| `order` | Where its pills stand among all plugins': lower first, 100 when left out |
| `commands` | Completion specs (below) |
| `activate()` | Called once when the plugin is switched on: subscribe here |
| `deactivate()` | Called when it is switched off or reloaded. Subscriptions and timers go by themselves. |

## Events

`swiftty.on(event, handler)` subscribes, from `activate()` on, and returns a function that unsubscribes.
A handler gets the tab and the event's details, and may be `async`.

| Event | When | Details |
|---|---|---|
| `tabOpened` | A tab is there: it opened, or the plugin was just switched on | |
| `tabClosed` | | |
| `prompt` | The tab waits for a command: it just opened, or a command ended | |
| `directoryChanged` | The tab's folder changed | `{ from }` |
| `environmentChanged` | A variable of the tab was set or removed | |
| `commandStarted` | A program started | `{ command }` |
| `commandFinished` | It ended | `{ command, exitCode, seconds }` |

`prompt` is the one most plugins want: "something may have changed, look again". Subscribe to the finer
ones to do less: a pill that only depends on a variable needs `prompt` and `environmentChanged` and never
asks the machine anything.

## What keeps this fast

- **Nothing runs for a plugin that didn't subscribe.** A plugin with only `commands` costs nothing while you work.
- **Nobody waits for you.** Handlers of different plugins run side by side, and each plugin's pills change
  when that plugin says so; a slow plugin delays only its own pills.
- **Events don't pile up.** While a tab's handlers for an event still run, the same event in that tab doesn't
  start them again: they run once more when done, for the latest state. So an old answer never overwrites
  a newer one.
- **Remember instead of asking again.** The tab object is yours to keep things on. Ask the machine only when
  something can have changed (see how `conda.js` looks for environments at most once a minute, or right
  after a `conda` command).
- **One engine.** Each plugin has a JavaScript context of its own, and all of them share one heap. A plugin's
  code runs on the app's main thread: keep it short, and do the waiting with `await`.

## The `tab`

An open tab is the same object every time your plugin sees it, in every handler and completion. Put what
you learned on it (`tab.scripts = …`); it goes away with the tab.

| | |
|---|---|
| `tab.id` | A unique text for the tab |
| `tab.cwd` | The tab's folder (an absolute path on its machine) |
| `tab.home` | The home folder there, or `null` |
| `tab.env` | The tab's variables, as an object (`tab.env.PATH`) |
| `tab.lastExit` | The exit code of the last command, or `null` |
| `tab.isLocal` | `false` when the tab is on another machine |
| `tab.host` | The machine's name as the app shows it |
| `tab.resolve(path)` | A path made absolute against the tab's folder, with `~` as home |
| `tab.abbreviate(path)` | A path with the home folder shortened to `~` |
| `await tab.run(program, ...arguments)` | Runs a program on the tab's machine, without a terminal and without a shell, in the tab's folder and with its variables. Resolves to `{ ok, code, out, text, lines }`: `ok` is true when it exited with 0, `out` is what it printed, `text` the same trimmed, `lines` its non-empty lines. What it prints as errors is dropped. A program that isn't there gives `ok: false`, never an exception. A last argument of `{ dir: "sub" }` runs it in another folder. |
| `await tab.read(path)` | A text file's contents (up to a megabyte), or `null` when it can't be read |
| `await tab.write(path, text)` | Writes a text file, making its folders. `true` when it was written. |
| `await tab.list(folder)` | What a folder holds: `[{ name, isFolder, isProgram }]`, empty when it can't be read |
| `tab.setPills(pills)` | What your plugin shows above the tab's prompt, replacing what it showed before. `[]` shows nothing. |
| `tab.insert(text)` | Puts text into the tab's command line |
| `tab.submit(line)` | Runs a line as if it was typed. `false` when the tab is busy. |

Everything asked of a tab goes to the machine the tab is on, through Swiftty's backend. The same plugin
works for a tab on this Mac and a tab on a server, and nothing is installed on the server for it.

`tab.run` gives the program no shell: `tab.run("git", "status", "--short")` starts `git` with those two
arguments. There are no pipes or globs to quote; do that work in JavaScript.

### Pills

```js
tab.setPills([{ id: "head", symbol: "arrow.triangle.branch", text: "main", tint: "orange", help: "On main" }]);
```

| | |
|---|---|
| `text` | What the pill says. A pill without text isn't shown. |
| `symbol` | An SF Symbol; the plugin's own when left out |
| `tint` | `accent`, `red`, `orange`, `yellow`, `green`, `blue`, `purple`; grey when left out |
| `help` | The tooltip |
| `id` | Unique within the plugin (it becomes `<plugin id>.<id>`); give one to a pill that comes and goes, so it animates as itself |
| `shrinks` | `true` for a pill that should give way first when space runs out (a long path) |
| `run` | A command line a click on the pill runs in its tab, as if typed: `"browse"` (the folder pill opens the file browser), `"git status"`. Left out, the pill only shows. |

## The rest of `swiftty`

| | |
|---|---|
| `swiftty.tabs` | Every open tab (for a timer that updates them all) |
| `await swiftty.fetch(url, { method, headers, body })` | An http(s) request. Resolves to `{ ok, status, text, headers, json() }`; never throws (`status` 0 and `error` when there was no answer). |
| `swiftty.storage.get(key, fallback)`, `.set(key, value)` | Small values kept between launches, per plugin (anything JSON can hold) |
| `setTimeout`, `setInterval`, `clearTimeout`, `clearInterval` | As in a browser. They stop when the plugin is switched off. |
| `swiftty.lines(text)` | A text's non-empty, trimmed lines (takes `null`) |
| `console.log(...)` | Writes to the unified log (Console.app, or `log stream --predicate 'subsystem == "io.github.honzakubita.Swiftty" AND category == "plugins"'`) |

A plugin has the JavaScript language and what is listed here. There is no `require`, no DOM and no direct
access to the app's windows.

## `commands`

A list of command specs. Each one describes a command's subcommands, options, and where the values of its
arguments come from.

```js
{ name: "switch", summary: "Switch branches", aliases: ["sw"],
  options: [
    { names: ["-c", "--create"], summary: "Create and switch to a new branch", hint: "new branch" },
    { names: ["-s", "--source"], summary: "From this commit", argument: branches },
  ],
  arguments: [branches, "files"],
  hints: [{ name: "branch", summary: "The branch to switch to" }],
  subcommands: [ /* more specs */ ] }
```

| | |
|---|---|
| `name`, `aliases`, `summary` | The command's name, other spellings, and a few words about it |
| `subcommands` | Specs of the same shape |
| `options` | `{ names, summary, argument, hint }`. An option with an `argument` (a source, see below) or a `hint` takes a value. A plain string is an option with just a name. |
| `arguments` | Where the positional arguments' values come from: a list of sources, merged. Left out, files are offered, like a shell's default. `[]` means nothing completes. |
| `hints` | What each positional argument is, in order: `"name"` or `{ name, summary, optional, repeats, symbol }`. They don't change what completes; they say what to type. |

### Sources

| | |
|---|---|
| `"files"`, `"directories"` | Files and folders on the tab's machine |
| `["debug", "release"]` | A fixed list of words |
| `({ words, current, tab }) => […]` | A function: `words` is the command and the words after it, `current` the partial word at the caret, `tab` the tab (with whatever you kept on it). It may be `async` and may ask the tab things. Return everything; Swiftty filters by what's typed. |
| `{ values: …, kind: "branch" }` or `{ values: …, symbol: "network" }` | A list or function, with an icon for its rows. Kinds: `command`, `subcommand`, `option`, `file`, `folder`, `branch`, `environment`, `value`. `symbol` is any SF Symbol. |

A source returns words, or rows with more to say: `{ text, detail, kind, symbol }`. `detail` is the dimmed
text on the right.

Prefer reading what you kept on the tab over asking it from a source: that is there the moment the list
opens. Ask from a source only for something too slow or too rare to gather on every prompt.

## Rules of thumb

- Show nothing when your tool isn't in play. Most folders aren't your project.
- Don't change anything unasked from a `prompt` handler: it runs after every command. No `git fetch`, no
  writing files. `tab.write`, `tab.submit` and the network are for things the person would expect of your plugin.
- When two installed plugins complete the same command, the one that sorts first (`order`, then name) wins.
- To share a plugin, send it to the [swiftty-plugins](https://github.com/HonzaKubita/swiftty-plugins)
  repository, where it is reviewed; then anyone can install it from Settings. Its `AGENTS.md` is written so a
  coding agent can write one for you.
