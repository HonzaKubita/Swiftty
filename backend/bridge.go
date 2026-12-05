package main

import (
	"bytes"
	"os"
	"os/exec"
	"strings"
	"time"
)

// The bridge runs a line inside a real shell, with the tab's variables going in and
// the shell's coming back. The backend's own command language is small; pipes, loops
// and the functions of the user's startup files (conda activate, nvm use) run here.
// When the line ends, the shell writes its folder, variables, aliases and function
// names into a folder the backend reads, so cd and export done there carry over.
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

// Runs $SWIFTTY_COMMAND, then saves the shell's state under $SWIFTTY_STATE.
const zshScript = `__swiftty_c=$SWIFTTY_COMMAND __swiftty_d=$SWIFTTY_STATE
unset SWIFTTY_COMMAND SWIFTTY_STATE
eval "$__swiftty_c"
__swiftty_s=$?
{
  print -rn -- "$PWD" > "$__swiftty_d/cwd"
  command env -0 > "$__swiftty_d/env"
  for __swiftty_k __swiftty_v in "${(@kv)aliases}"; do print -rN -- "$__swiftty_k" "$__swiftty_v"; done > "$__swiftty_d/aliases"
  print -rN -- ${(k)functions} > "$__swiftty_d/functions"
} 2>/dev/null
exit $__swiftty_s
`

const shScript = `__swiftty_c=$SWIFTTY_COMMAND; __swiftty_d=$SWIFTTY_STATE
unset SWIFTTY_COMMAND SWIFTTY_STATE
eval "$__swiftty_c"
__swiftty_s=$?
{
  printf %s "$PWD" > "$__swiftty_d/cwd"
  env -0 > "$__swiftty_d/env"
} 2>/dev/null
exit $__swiftty_s
`

// command says how to start the shell for one line. login also reads the login files.
func (b bridge) command(line, stateDir string, env map[string]string, login bool) (string, []string, map[string]string) {
	out := map[string]string{}
	for k, v := range env {
		out[k] = v
	}
	out["SWIFTTY_COMMAND"] = line
	out["SWIFTTY_STATE"] = stateDir
	var args []string
	switch b.name {
	case "zsh":
		if login {
			args = append(args, "-l")
		}
		// Interactive, so the aliases and functions of .zshrc exist.
		args = append(args, "-i", "-c", zshScript)
	case "bash":
		if login {
			args = append(args, "-l")
		}
		args = append(args, "-c", shScript)
	default:
		args = append(args, "-c", shScript)
	}
	return b.path, args, out
}

type snapshot struct {
	cwd       string
	env       map[string]string
	aliases   map[string]string
	functions map[string]bool
}

// readSnapshot reads what the shell saved; nil when it didn't get to (the line ended with exit or exec).
func readSnapshot(dir string) *snapshot {
	raw, err := os.ReadFile(dir + "/env")
	if err != nil || len(raw) == 0 {
		return nil
	}
	fields := func(name string) []string {
		data, _ := os.ReadFile(dir + "/" + name)
		var out []string
		for _, f := range bytes.Split(data, []byte{0}) {
			out = append(out, string(f))
		}
		return out
	}
	s := &snapshot{env: map[string]string{}, aliases: map[string]string{}, functions: map[string]bool{}}
	for _, entry := range bytes.Split(raw, []byte{0}) {
		if eq := bytes.IndexByte(entry, '='); eq > 0 {
			s.env[string(entry[:eq])] = string(entry[eq+1:])
		}
	}
	s.env = cleanEnv(s.env)
	pairs := fields("aliases")
	for i := 0; i+1 < len(pairs); i += 2 {
		if pairs[i] != "" {
			s.aliases[pairs[i]] = pairs[i+1]
		}
	}
	for _, f := range fields("functions") {
		if f != "" {
			s.functions[f] = true
		}
	}
	if cwd, err := os.ReadFile(dir + "/cwd"); err == nil {
		s.cwd = string(cwd)
	}
	return s
}

// cleanEnv keeps an environment as the backend holds it: without what belongs to one
// shell process, and with path lists free of the repeats startup files add each run.
func cleanEnv(env map[string]string) map[string]string {
	out := map[string]string{}
	for k, v := range env {
		if strings.HasPrefix(k, "SWIFTTY_") || k == "_" || k == "SHLVL" || k == "PWD" || k == "OLDPWD" {
			continue
		}
		out[k] = v
	}
	for _, key := range []string{"PATH", "MANPATH", "INFOPATH", "FPATH"} {
		value, ok := out[key]
		if !ok {
			continue
		}
		seen := map[string]bool{}
		var parts []string
		for _, part := range strings.Split(value, ":") {
			if !seen[part] {
				seen[part] = true
				parts = append(parts, part)
			}
		}
		out[key] = strings.Join(parts, ":")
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

// startupSnapshot reads the user's environment, aliases and functions from their shell,
// once when a tab starts (an app launched from the Dock, or a command run through ssh,
// has almost no PATH of its own).
func (b bridge) startupSnapshot(base map[string]string, home string) *snapshot {
	fallback := &snapshot{env: cleanEnv(base), aliases: map[string]string{}, functions: map[string]bool{}}
	dir, err := os.MkdirTemp("", "swiftty-startup-")
	if err != nil {
		return fallback
	}
	defer os.RemoveAll(dir)
	path, args, env := b.command(":", dir, base, true)
	cmd := exec.Command(path, args...)
	cmd.Env = envList(env)
	cmd.Dir = home
	if err := cmd.Start(); err != nil {
		return fallback
	}
	done := make(chan struct{})
	go func() { cmd.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(8 * time.Second):
		// Startup files that wait for something must not keep the tab waiting.
		cmd.Process.Kill()
		<-done
	}
	s := readSnapshot(dir)
	if s == nil || s.env["PATH"] == "" {
		return fallback
	}
	s.cwd = ""
	return s
}
