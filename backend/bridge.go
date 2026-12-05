package main

import (
	"bytes"
	"os"
	"os/exec"
	"regexp"
	"sort"
	"strings"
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

func findBridge() bridge {
	for _, name := range []string{"zsh", "bash"} {
		for _, dir := range []string{"/bin/", "/usr/bin/", "/usr/local/bin/", "/opt/homebrew/bin/"} {
			if info, err := os.Stat(dir + name); err == nil && !info.IsDir() {
				return bridge{name, dir + name}
			}
		}
	}
	return bridge{"sh", "/bin/sh"}
}

// Runs $SWIFTTY_COMMAND with the tab's aliases, then saves the shell's folder and
// variables under $SWIFTTY_STATE.
const bridgeScript = `__swiftty_c=$SWIFTTY_COMMAND; __swiftty_d=$SWIFTTY_STATE
unset SWIFTTY_COMMAND SWIFTTY_STATE
. "$__swiftty_d/aliases"
eval "$__swiftty_c"
__swiftty_s=$?
{
  printf %s "$PWD" > "$__swiftty_d/cwd"
  command env -0 > "$__swiftty_d/env"
} 2>/dev/null
exit $__swiftty_s
`

// An alias name a shell takes without quoting.
var plainAliasName = regexp.MustCompile(`^[A-Za-z0-9_.,:+@%/-]+$`)

func quote(s string) string { return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'" }

// command says how to start the shell for one line, and writes what it needs into stateDir.
func (b bridge) command(line, stateDir string, env, aliases map[string]string) (string, []string, map[string]string) {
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
		if plainAliasName.MatchString(name) && !strings.HasPrefix(name, "-") {
			names = append(names, name)
		}
	}
	sort.Strings(names)
	for _, name := range names {
		defined.WriteString("alias " + name + "=" + quote(aliases[name]) + "\n")
	}
	os.WriteFile(stateDir+"/aliases", []byte(defined.String()), 0o600)

	var args []string
	switch b.name {
	case "zsh":
		args = []string{"-f", "-c", bridgeScript}
	case "bash":
		args = []string{"--noprofile", "--norc", "-c", bridgeScript}
	default:
		args = []string{"-c", bridgeScript}
	}
	return b.path, args, out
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

// readSnapshot reads what the shell saved; nil when it didn't get to (the line ended with exit or exec).
func readSnapshot(dir string) *snapshot {
	raw, err := os.ReadFile(dir + "/env")
	if err != nil || len(raw) == 0 {
		return nil
	}
	s := &snapshot{env: map[string]string{}, aliases: map[string]string{}}
	for _, entry := range nulFields(raw) {
		if eq := strings.IndexByte(entry, '='); eq > 0 {
			s.env[entry[:eq]] = entry[eq+1:]
		}
	}
	s.env = cleanEnv(s.env)
	if data, err := os.ReadFile(dir + "/aliases.out"); err == nil {
		pairs := nulFields(data)
		for i := 0; i+1 < len(pairs); i += 2 {
			if pairs[i] != "" {
				s.aliases[pairs[i]] = pairs[i+1]
			}
		}
	}
	if cwd, err := os.ReadFile(dir + "/cwd"); err == nil {
		s.cwd = string(cwd)
	}
	return s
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

// MARK: Bringing a shell's setup over

// What the user's own shell sets up when they log in, written out for Swiftty to read.
// This is the one time Swiftty reads another shell's startup files, and only when asked.
const importZsh = `{
  command env -0 > "$SWIFTTY_STATE/env"
  for __swiftty_k __swiftty_v in "${(@kv)aliases}"; do print -rN -- "$__swiftty_k" "$__swiftty_v"; done > "$SWIFTTY_STATE/aliases.out"
} 2>/dev/null
`

const importBash = `{
  command env -0 > "$SWIFTTY_STATE/env"
  for __swiftty_k in "${!BASH_ALIASES[@]}"; do printf '%s\0%s\0' "$__swiftty_k" "${BASH_ALIASES[$__swiftty_k]}"; done > "$SWIFTTY_STATE/aliases.out"
} 2>/dev/null
`

// loginShell is the shell whose setup can be brought over: the user's own when it is zsh
// or bash, else whichever of the two the machine has. Empty when there is neither.
func loginShell(env map[string]string) bridge {
	if path := env["SHELL"]; path != "" {
		name := path[strings.LastIndexByte(path, '/')+1:]
		if info, err := os.Stat(path); (name == "zsh" || name == "bash") && err == nil && !info.IsDir() {
			return bridge{name, path}
		}
	}
	if b := findBridge(); b.name != "sh" {
		return b
	}
	return bridge{}
}

// importSnapshot starts the shell as a login would (so every startup file is read) and
// returns the variables and aliases it ends up with. Nil when that didn't work.
func (b bridge) importSnapshot(base map[string]string, home string) *snapshot {
	dir, err := os.MkdirTemp("", "swiftty-import-")
	if err != nil {
		return nil
	}
	defer os.RemoveAll(dir)
	script := importZsh
	if b.name == "bash" {
		script = importBash
	}
	// Interactive, so the aliases of .zshrc and .bashrc exist.
	cmd := exec.Command(b.path, "-l", "-i", "-c", script)
	env := map[string]string{}
	for k, v := range base {
		env[k] = v
	}
	env["SWIFTTY_STATE"] = dir
	cmd.Env = envList(env)
	cmd.Dir = home
	if err := cmd.Start(); err != nil {
		return nil
	}
	done := make(chan struct{})
	go func() { cmd.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(15 * time.Second):
		// Startup files that wait for something.
		cmd.Process.Kill()
		<-done
	}
	return readSnapshot(dir)
}
