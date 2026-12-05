# Writing a Swiftty plugin

A plugin teaches Swiftty about one tool. It can contribute four things, all optional:

| | What it is | Where it shows |
|---|---|---|
| **Completions** | A spec of the tool's subcommands, options and argument values | The list above the prompt |
| **Argument hints** | What each argument of a command is | Chips above the command line, one per argument, while the command is typed |
| **Probes** | Small shell snippets that report state after every command | (invisible: they feed the other two) |
| **Status pills** | Labels built from that state | The row above the prompt (folder, git branch, …) |

> **Just want one that exists?** Open **Settings › Plugins**: the plugins in the
> [swiftty-plugins](https://github.com/HonzaKubita/swiftty-plugins) repository are listed there with an
> **Install** button. That repository's [AGENTS.md](https://github.com/HonzaKubita/swiftty-plugins/blob/main/AGENTS.md)
> is also the best place to send a coding agent that should write a plugin for you: it describes the JSON
> format completely, without needing this source tree.

There are two ways to write one:

- **A JSON file** you drop into a folder. No Xcode, no rebuilding, works in the app you already have.
  Start here.
- **A Swift file** compiled into Swiftty, for plugins that need real logic, and for sharing with everyone
  through a pull request.

Both can do the same things, and both work on this Mac and on servers that have Swiftty's backend.

## The quick way: a JSON plugin

1. Open **Settings › Plugins** and click **Open Plugins Folder**
   (`~/Library/Application Support/Swiftty/Plugins`).
2. Put a `.json` file there. **Add Example** writes `npm.json`, a small working plugin to start from.
3. Click **Reload**. It works at once, in every open tab.

To share it, send it to the [swiftty-plugins](https://github.com/HonzaKubita/swiftty-plugins) repository;
then anyone can install it from Settings.

If a file has a mistake, Settings shows it with what's wrong and where.

```json
{
  "id": "npm",
  "name": "npm",
  "summary": "Shows when a folder is an npm project and completes its scripts.",
  "symbol": "shippingbox",

  "probes": {
    "name": "[ -f package.json ] && sed -n 's/^ *\"name\": *\"\\([^\"]*\\)\".*/\\1/p' package.json | head -n 1",
    "scripts": "[ -f package.json ] && sed -n '/\"scripts\"/,/}/{/\"scripts\"/!s/^ *\"\\([^\"]*\\)\":.*/\\1/p;}' package.json"
  },

  "pills": [
    { "symbol": "shippingbox", "text": "{name}", "tint": "red", "help": "npm package {name}" }
  ],

  "commands": [
    {
      "name": "npm",
      "summary": "Node package manager",
      "subcommands": [
        { "name": "run", "summary": "Run a script", "arguments": [ { "probe": "scripts" } ] },
        { "name": "install", "aliases": ["i"], "summary": "Install dependencies",
          "options": [ { "names": ["-D", "--save-dev"], "summary": "As a dev dependency" } ],
          "arguments": [] }
      ]
    }
  ]
}
```

| Key | Meaning |
|---|---|
| `id` | Required. Lowercase letters, digits, `-`, `_`. Must not be a built-in's id (`core`, `git`, `conda`). |
| `name`, `summary`, `symbol` | How it appears in Settings. `symbol` is an [SF Symbol](https://developer.apple.com/sf-symbols/) name. |
| `probes` | Name → shell snippet, run after every command. See [Probes](#probes) for the rules. |
| `pills` | Each has `text`, and optionally `symbol`, `tint`, `help`, `when`. |
| `commands` | Each has `name`, and optionally `summary`, `aliases`, `subcommands`, `options`, `arguments`, `hints`. |

`hints` says what each positional argument is, in order. Each is a name, or
`{ "name": "branch", "summary": "The branch to switch to", "optional": true, "repeats": true }`. An option
that takes a value gets `"hint": "name"` next to its `names`. See [Argument hints](#argument-hints).

**Pills.** `{name}` in `text` or `help` becomes the first line that probe printed, and a pill is hidden while
any probe it mentions printed nothing. For a fixed label, name the probe that decides in `when`:
`{ "text": "npm", "when": "scripts" }`. Tints: `secondary` (default), `accent`, `red`, `orange`, `yellow`,
`green`, `blue`, `purple`.

**Arguments.** `arguments` lists where a command's values come from; an option's `argument` is a single one:

| Source | Completes |
|---|---|
| `"files"`, `"directories"` | Paths |
| `{ "values": ["dev", "prod"] }` | A fixed list |
| `{ "probe": "scripts" }` | One word per line the probe printed |

Leave `arguments` out and the command completes files, as a shell would; `[]` means it takes none. Add
`"symbol": "play"` to a source to choose the icon of its rows.

Probe names are local to your file (`scripts` is reported as `npm.scripts`). To read another plugin's probe,
write its full key, such as `git.head`.

A JSON plugin can't replace a command a built-in plugin already completes (`git`, `conda`, `cd`, …).

## The full way: a Swift plugin

Built-in plugins are compiled into the app. Each one is a single Swift file in
[`Sources/Swiftty/Plugins/Builtin`](Sources/Swiftty/Plugins/Builtin), and a pull request is how one gets added.
[`GitPlugin.swift`](Sources/Swiftty/Plugins/Builtin/GitPlugin.swift) and
[`CondaPlugin.swift`](Sources/Swiftty/Plugins/Builtin/CondaPlugin.swift) are good ones to copy.

### A complete example

```swift
// Sources/Swiftty/Plugins/Builtin/NodePlugin.swift
import Foundation

struct NodePlugin: SwifttyPlugin {
    let id = "node"
    let name = "Node.js"
    let summary = "Shows the project's package name and completes npm scripts."
    let symbol = "hexagon"          // SF Symbol, shown in Settings › Plugins

    let probes = [
        // Prints one script name per line; nothing when there's no package.json.
        ShellProbe("node.scripts", #"[ -f package.json ] && sed -n '/"scripts"/,/}/{/"scripts"/!s/^ *"\([^"]*\)":.*/\1/p;}' package.json"#),
    ]

    func pills(for shell: ShellSnapshot) -> [StatusPill] {
        guard !shell.lines("node.scripts").isEmpty else { return [] }
        return [StatusPill(id: "node.project", symbol: "hexagon", text: "npm", tint: .green)]
    }

    var commands: [CommandSpec] {
        let scripts = ArgumentSource.words { $0.lines("node.scripts") }
        return [CommandSpec("npm", "Node package manager", subcommands: [
            CommandSpec("run", "Run a script", arguments: [scripts]),
            CommandSpec("install", "Install dependencies", aliases: ["i"], options: [
                .init("-D", "--save-dev", summary: "As a dev dependency"),
            ], arguments: []),
        ])]
    }
}
```

Then add it to the list in [`PluginRegistry.swift`](Sources/Swiftty/Plugins/PluginRegistry.swift):

```swift
nonisolated static let builtins: [any SwifttyPlugin] = [
    CorePlugin(), GitPlugin(), CondaPlugin(),
    NodePlugin(),
]
```

That's all: it appears in Settings › Plugins with a switch, its pills join the row in list order, and its
completions work on this Mac and on servers that have Swiftty's backend.

### Completions

A `CommandSpec` describes one command. The engine walks the words already typed down the spec's
`subcommands`, then offers what fits at the caret:

- **`subcommands`**: nested `CommandSpec`s. Their `summary` shows dimmed on the right of the row.
- **`options`**: offered once the word starts with `-`. Give an option an `argument` when it takes a value
  (`-n <env>`), and that value completes too.
- **`arguments`**: where positional values come from. Several sources are merged in order.
  - `nil` (the default) means "not specified": files, like a shell would.
  - `[]` means the command takes nothing.

Argument sources:

| Source | Completes |
|---|---|
| `.files`, `.directories` | Paths, on whichever machine the shell runs on |
| `.oneOf(["zsh", "bash"])` | A fixed list |
| `.words(kind: .branch) { shell in … }` | Words computed from the shell's state (usually probe output) |
| `.custom { request in … }` | Full control: return `[Completion]`, may be `async` |

Return everything you know; Swiftty filters by what's typed (prefix matches first, then matches anywhere),
escapes the inserted text for the shell, and removes duplicates. `sudo`, `env VAR=x` and similar wrappers in
front of your command are skipped for you.

## Argument hints

Completions offer values; hints say what a value *is*. While a command is typed, Swiftty lays it out above
the prompt as a row of chips, one per argument:

- an argument already typed shows a check mark and its value,
- the one being typed is lit, with a line beside the row saying what it is,
- the ones still to come are outlined, dashed when they can be left out,
- one that repeats counts its values, and options already given appear as chips with theirs.

For `git clone https://… ` that is: `git clone` · ✓ url https://… · **folder** optional · "Where to put it".

```swift
CommandSpec("clone", "Copy a repository", arguments: [.directories],
            hints: [.init("url", "Where the repository is"), .init("folder", "Where to put it", optional: true)])

CommandSpec("commit", "Record changes", options: [
    .init("-m", "--message", summary: "Commit message", hint: "message"),
])
```

- `hints` are positional: the first describes the first argument. `optional: true` shows it in brackets;
  `repeats: true` (last hint only) keeps it current for every further argument.
- Give every option that takes a value a `hint` (or an `argument` source): it is how Swiftty knows the next
  word belongs to the option and isn't an argument.
- Hints don't change what completes. A command can have hints and no completions (a URL can't be completed,
  but it can be named).
- Keep the name to a word or two and the summary to a short phrase without a full stop.
- Each chip has an icon. Swiftty picks one from the name (`branch`, `folder`, `file`, `url`, `message`,
  `image`, `remote` and other common names have their own); give `symbol:` (JSON: `"symbol"`) with an SF Symbol
  name to choose another.

## Probes

A probe is a line or two of shell whose standard output Swiftty reads **after every command**, and whenever
the tab's folder or variables change. That is what keeps pills current: change branch, activate an
environment, and the pills follow.

Swiftty has no shell of its own to run them in, so its backend runs all the probes together in one `sh`,
in the tab's folder and with the tab's variables.

```swift
ShellProbe("git.head", "git symbolic-ref --quiet --short HEAD 2>/dev/null")
```

Rules:

- **Be fast**: a few milliseconds. The prompt doesn't wait for probes, but the pills are stale until they
  finish. Read a file or a variable rather than starting a slow program (`conda env list` takes a second;
  reading `~/.conda/environments.txt` is instant).
- **POSIX `sh` syntax only.** Probes run in `/bin/sh`, on Macs and on Linux servers alike.
- **Only exported variables are visible** (`$CONDA_DEFAULT_ENV`, `$VIRTUAL_ENV`, `$PWD`). There are no
  shell-local variables, aliases or functions to look at.
- **Print nothing when there's nothing to say.** stderr is discarded.
- **Don't change anything.** Probes run in their own `sh` and can't set the tab's variables anyway.
- Name the key `<plugin id>.<name>`.

Probes run in order in that one `sh`, so a later one can reuse a variable an earlier one set
(prefix such variables with `_swiftty_`).

Not everything needs a probe. The tab's variables are in the snapshot already (`shell.environment`), so a
pill for `$CONDA_DEFAULT_ENV` or `$AWS_PROFILE` reads it there; in a JSON plugin, write `{$AWS_PROFILE}` in
a pill's `text` or `help`, or `"when": "$AWS_PROFILE"`. Use a probe when something has to be worked out:
read from a file, trimmed, listed.

Read the output back from a `ShellSnapshot`:

```swift
shell["git.head"]          // String?, nil when the probe printed nothing
shell.lines("git.refs")    // [String], one per non-empty line
shell.cwd, shell.home, shell.isLocal, shell.lastExitCode
shell.environment["VIRTUAL_ENV"]   // the tab's variables, no probe needed
shell.abbreviated(path)    // "/Users/me/x" → "~/x"
```

Probes are the only way a plugin learns about the shell, which is why plugins work unchanged on servers: the
backend there runs them and sends back what they printed (see [`ProbeScript.swift`](Sources/Swiftty/Plugins/ProbeScript.swift)).

### Status pills

`pills(for:)` is a pure function from a `ShellSnapshot` to the pills to show. Return `[]` when your tool isn't
in play; a pill that is always there is noise.

```swift
StatusPill(id: "conda.env", symbol: "shippingbox", text: name, tint: .green, help: "Conda environment \(name)")
```

`id` must be unique across plugins, `symbol` is an SF Symbol name, and `help` is the tooltip.

## Testing

[`Tests/SwifttyTests/CompletionTests.swift`](Tests/SwifttyTests/CompletionTests.swift) shows how to test a
plugin without a terminal: build a `ShellSnapshot` with the values your probes would report, and assert on
the completions and pills.

```bash
swift test
```

To try it in the app, build with `scripts/bundle.sh` (it needs Go, for the backend) and run any command:
probes are read from the enabled plugins each time they run.
