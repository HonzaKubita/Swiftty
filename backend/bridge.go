package main

import (
	"bytes"
	"context"
	"errors"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"syscall"
	"time"
)

// The bridge runs a line inside a real shell, with the tab's variables and aliases going
// in and the shell's folder and variables coming back. The backend's own command language
// is small; pipes, redirection and loops run here.
//
// The shell starts bare: it reads none of its own startup files (.zshrc, .bashrc). What a
// tab knows comes from Swiftty's startup file (see env.go), not from another shell's.
type bridge struct {
	name string // zsh, bash or sh
	path string
}

// findBridge picks the shell that lines are handed to: the user's own when that is zsh
// or bash, else whichever of the two the PATH has, else sh.
func findBridge(env map[string]string) bridge {
	if shell := loginShell(env); shell.name != "" {
		return shell
	}
	if path := onPath("sh", env["PATH"]); path != "" {
		return bridge{"sh", path}
	}
	return bridge{"sh", "/bin/sh"}
}

// loginShell is the shell whose setup can be brought over, which is also the one to hand
// lines to: the user's own ($SHELL) when it is zsh or bash, else whichever of the two
// the PATH has. Empty when there is neither.
func loginShell(env map[string]string) bridge {
	if path := env["SHELL"]; filepath.IsAbs(path) && isProgram(path) {
		if name := filepath.Base(path); name == "zsh" || name == "bash" {
			return bridge{name, path}
		}
	}
	for _, name := range []string{"zsh", "bash"} {
		if path := onPath(name, env["PATH"]); path != "" {
			return bridge{name, path}
		}
	}
	return bridge{}
}

func isProgram(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.Mode().IsRegular() && syscall.Access(path, mayRun) == nil
}

// onPath finds a program in a PATH's folders, as exec.LookPath does in the backend's
// own. Folders that aren't absolute are passed over: a shell to rely on isn't taken
// from wherever the backend happens to stand.
func onPath(name, list string) string {
	for _, dir := range filepath.SplitList(list) {
		if file := filepath.Join(dir, name); filepath.IsAbs(dir) && isProgram(file) {
			return file
		}
	}
	return ""
}

// Runs $SWIFTTY_COMMAND with the tab's aliases, and saves the shell's folder and
// variables under $SWIFTTY_STATE when the shell ends, however the line ends it: by running
// out, by "exit", or by a signal that the shell answers by ending. (After "exec" there
// is no shell left to save anything, SIGKILL asks no one, and a line that sets a trap
// of its own on EXIT takes the place of this one.)
//
//   - The save is a trap on EXIT. bash runs that trap also when a signal ends it, and
//     needs nothing more. zsh and dash don't: for them SIGINT and SIGTERM are trapped, and
//     the trap saves and then ends the shell by the same signal. A trapped signal waits
//     for the command the shell is running, as the shell itself waits before it gives in
//     to ⌃C; what differs from the shell's own way is that it now waits for that command
//     on SIGTERM too, and doesn't leave it behind. SIGHUP is left alone: it comes when the
//     tab closes, and then nobody is left to hand anything back to.
//   - Only the shell itself saves and signals itself. zsh runs a loop, a function or a
//     group in a pipeline as a copy of itself that keeps these traps (ZSH_SUBSHELL says
//     which one is the copy): a copy that a signal reaches ends by that signal, and has
//     nothing to save, its folder and variables being its own.
//   - The folder and the variables are written apart, and "done" last: without it nothing
//     is taken, with it whatever is there (a shell whose PWD was unset has no folder to say).
//   - The tab's aliases must not reach the wrapper's own words. Aliases are applied when a
//     command is read: everything here is read before the aliases exist (the functions,
//     and the braces around the last two commands, which are read as one), and the traps,
//     which are read when they run, are backslashed. env is called by its path.
const bridgeScript = `__swiftty_d=$SWIFTTY_STATE
__swiftty_c=$SWIFTTY_COMMAND
unset SWIFTTY_STATE SWIFTTY_COMMAND
__swiftty_save() {
  [ "${ZSH_SUBSHELL:-0}" = 0 ] || return 0
  trap - EXIT
  printf %s "$PWD" > "$__swiftty_d/cwd"
  /usr/bin/env -0 > "$__swiftty_d/env" && : > "$__swiftty_d/done"
}
__swiftty_end() {
  trap - "$1"
  if [ "${ZSH_SUBSHELL:-0}" != 0 ]; then zmodload zsh/system && kill -s "$1" "$sysparams[pid]"; fi
  __swiftty_save
  kill -s "$1" "$$"
}
trap '\__swiftty_save' EXIT
if [ -z "${BASH_VERSION-}" ]; then
  trap '\__swiftty_end INT' INT
  trap '\__swiftty_end TERM' TERM
fi
{
  . "$__swiftty_d/aliases"
  eval "$__swiftty_c"
}
`

// An alias name a shell takes without quoting.
var plainAliasName = regexp.MustCompile(`^[A-Za-z0-9_.,:+@%/-]+$`)

func quote(s string) string { return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'" }

// command says how to start the shell for one line, and writes what it needs into stateDir.
func (b bridge) command(line, stateDir string, env, aliases map[string]string) (string, []string, map[string]string, error) {
	out := map[string]string{}
	for k, v := range env {
		out[k] = v
	}
	out["SWIFTTY_COMMAND"] = line
	out["SWIFTTY_STATE"] = stateDir

	var defined strings.Builder
	if b.name == "bash" {
		// bash only expands aliases in scripts when asked.
		defined.WriteString("shopt -s expand_aliases\n")
	}
	names := make([]string, 0, len(aliases))
	for name := range aliases {
		// Only zsh takes a slash in an alias's name; the others would complain on every line.
		if plainAliasName.MatchString(name) && !strings.HasPrefix(name, "-") && (b.name == "zsh" || !strings.Contains(name, "/")) {
			names = append(names, name)
		}
	}
	sort.Strings(names)
	for _, name := range names {
		// Backslashed, so that an alias called "alias" doesn't rewrite the lines after it.
		defined.WriteString(`\alias ` + name + "=" + quote(aliases[name]) + "\n")
	}
	if err := os.WriteFile(filepath.Join(stateDir, "aliases"), []byte(defined.String()), 0o600); err != nil {
		return "", nil, nil, err
	}

	var args []string
	switch b.name {
	case "zsh":
		args = []string{"-f", "-c", bridgeScript}
	case "bash":
		args = []string{"--noprofile", "--norc", "-c", bridgeScript}
	default:
		args = []string{"-c", bridgeScript}
	}
	return b.path, args, out, nil
}

type snapshot struct {
	cwd     string
	env     map[string]string
	aliases map[string]string
}

func nulFields(data []byte) []string {
	var out []string
	for _, f := range bytes.Split(data, []byte{0}) {
		out = append(out, string(f))
	}
	return out
}

// readSnapshot reads what a shell saved. Nil without an error when it saved nothing: the
// line ended with exec, or the shell was killed. "done" is written last (see
// bridgeScript): without it nothing is taken. The folder may be missing or empty; the
// variables may not.
func readSnapshot(dir string) (*snapshot, error) {
	if _, err := os.Stat(filepath.Join(dir, "done")); errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	} else if err != nil {
		return nil, err
	}
	s, err := readSetup(dir)
	if err != nil {
		return nil, err
	}
	cwd, err := os.ReadFile(filepath.Join(dir, "cwd"))
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	s.cwd = string(cwd)
	return s, nil
}

// readSetup reads the variables a shell wrote down, and its aliases when it wrote those.
func readSetup(dir string) (*snapshot, error) {
	raw, err := os.ReadFile(filepath.Join(dir, "env"))
	if err != nil {
		return nil, err
	}
	s := &snapshot{env: map[string]string{}, aliases: map[string]string{}}
	for _, entry := range nulFields(raw) {
		if eq := strings.IndexByte(entry, '='); eq > 0 {
			s.env[entry[:eq]] = entry[eq+1:]
		}
	}
	s.env = cleanEnv(s.env)
	data, err := os.ReadFile(filepath.Join(dir, "aliases.out"))
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	pairs := nulFields(data)
	for i := 0; i+1 < len(pairs); i += 2 {
		if pairs[i] != "" {
			s.aliases[pairs[i]] = pairs[i+1]
		}
	}
	return s, nil
}

// cleanEnv keeps an environment as the backend holds it: without what belongs to one
// shell process, and with path lists free of repeats.
func cleanEnv(env map[string]string) map[string]string {
	out := map[string]string{}
	for k, v := range env {
		if strings.HasPrefix(k, "SWIFTTY_") || k == "_" || k == "SHLVL" || k == "PWD" || k == "OLDPWD" {
			continue
		}
		out[k] = v
	}
	for _, key := range []string{"PATH", "MANPATH", "INFOPATH", "FPATH"} {
		if value, ok := out[key]; ok {
			out[key] = strings.Join(unique(strings.Split(value, ":")), ":")
		}
	}
	return out
}

func unique(items []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, item := range items {
		if !seen[item] {
			seen[item] = true
			out = append(out, item)
		}
	}
	return out
}

func envList(env map[string]string) []string {
	out := make([]string, 0, len(env))
	for k, v := range env {
		out = append(out, k+"="+v)
	}
	return out
}

// apart prepares a program that runs without a terminal, in a process group of its own.
// When its time is up (the context ends) the whole group is killed: the program and what
// it started. Its output is waited for until everyone who could write to it has let go,
// but for no longer than a second after the program has ended or its time was up: a
// child that is left holding it (having left the group, or the program having ended in
// time) doesn't hold up the answer.
func apart(ctx context.Context, path string, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, path, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		// This is called while the program has not been collected, so its number still
		// names its group. Nobody left in the group means it is over already; macOS says
		// "not permitted" for that when those left are all on their way out.
		if err := syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL); err != nil && err != syscall.ESRCH && err != syscall.EPERM {
			return err
		} else if err != nil {
			return os.ErrProcessDone
		}
		return nil
	}
	cmd.WaitDelay = time.Second
	return cmd
}

// MARK: Bringing a shell's setup over

// What the user's own shell sets up when they log in, written out for Swiftty to read.
// This is the one time Swiftty reads another shell's startup files, and only when asked.
//
// The shell starts as a login would, so by the time these run the user's aliases exist
// and would be applied to the scripts' own words. The first line turns that off (its
// words are backslashed, which no alias gets past), and only then is the script itself
// read, from $SWIFTTY_IMPORT. The last thing a script does is leave a file called "done":
// without it, what was written isn't taken.
var importStart = map[string]string{
	"zsh": `\setopt no_aliases
\eval "$SWIFTTY_IMPORT"
`,
	"bash": `\shopt -u expand_aliases
\eval "$SWIFTTY_IMPORT"
`,
}

const importZsh = `/usr/bin/env -0 > "$SWIFTTY_STATE/env" &&
for __swiftty_k __swiftty_v in "${(@kv)aliases}"; do print -rN -- "$__swiftty_k" "$__swiftty_v"; done > "$SWIFTTY_STATE/aliases.out" &&
: > "$SWIFTTY_STATE/done"
`

// bash lists its aliases as the commands that would define them again ("alias -p"), and
// reads them best itself: a function called alias takes each definition as bash has
// unquoted it. (The BASH_ALIASES table would say the same, but only bash 4 has it, and
// macOS comes with 3.2.)
const importBash = `__swiftty_all=$(alias -p) &&
/usr/bin/env -0 > "$SWIFTTY_STATE/env" &&
alias() {
  for __swiftty_a in "$@"; do
    [ "$__swiftty_a" = -- ] || printf '%s\0%s\0' "${__swiftty_a%%=*}" "${__swiftty_a#*=}"
  done
} &&
eval "$__swiftty_all" > "$SWIFTTY_STATE/aliases.out" &&
: > "$SWIFTTY_STATE/done"
`

// How long a shell gets to start and write its setup down. Startup files that wait for
// something (a password, a network) don't get longer.
const importPatience = 15 * time.Second

// importSnapshot starts the shell as a login would (so every startup file is read) and
// returns the variables and aliases it ends up with.
func (b bridge) importSnapshot(base map[string]string, home string) (*snapshot, error) {
	dir, err := os.MkdirTemp("", "swiftty-import-")
	if err != nil {
		return nil, err
	}
	defer discard(dir)
	script := importZsh
	if b.name == "bash" {
		script = importBash
	}
	ctx, cancel := context.WithTimeout(context.Background(), importPatience)
	defer cancel()
	// Interactive, so the aliases of .zshrc and .bashrc exist.
	cmd := apart(ctx, b.path, "-l", "-i", "-c", importStart[b.name])
	env := map[string]string{}
	for k, v := range base {
		env[k] = v
	}
	env["SWIFTTY_STATE"] = dir
	env["SWIFTTY_IMPORT"] = script
	cmd.Env = envList(env)
	cmd.Dir = home
	runErr := cmd.Run()
	if ctx.Err() != nil {
		return nil, errors.New(b.name + " didn't finish starting in " + importPatience.String())
	}
	if _, err := os.Stat(filepath.Join(dir, "done")); err != nil {
		// How the shell itself ended says more than the missing file does.
		if runErr != nil {
			return nil, errors.New(b.name + " didn't write its setup down: " + runErr.Error())
		}
		return nil, errors.New(b.name + " didn't write its setup down")
	}
	return readSetup(dir)
}
