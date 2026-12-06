package main

import (
	"os"
	"os/user"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"
)

// A tab's variables come from two places, and no shell is started for either:
//
//  1. The machine's own settings, read from where the system keeps them
//     (/etc/paths and /etc/paths.d on a Mac, /etc/environment on Linux).
//  2. The user's ~/.swifttyrc, Swiftty's startup file, in Swiftty's own command language:
//
//     # a comment
//     export PATH=/opt/homebrew/bin:$PATH
//     export EDITOR=nvim
//     alias ll='ls -alF'
//     unset SOMETHING
//
// The file lives on the machine the tab is on: a server has its own.

// RCName is the startup file's name, in the home folder.
const RCName = ".swifttyrc"

func rcPath(home string) string { return strings.TrimSuffix(home, "/") + "/" + RCName }

// ownEnvironment is the environment the backend itself was started with.
func ownEnvironment() map[string]string {
	env := map[string]string{}
	for _, kv := range os.Environ() {
		if eq := strings.IndexByte(kv, '='); eq > 0 {
			env[kv[:eq]] = kv[eq+1:]
		}
	}
	return env
}

// baseEnvironment is what a tab starts with before the startup file is read.
func baseEnvironment(lang string, shell bridge) map[string]string {
	env := ownEnvironment()
	if runtime.GOOS == "darwin" {
		// What /usr/libexec/path_helper works out for a login shell.
		paths := pathLines("/etc/paths")
		if items, err := os.ReadDir("/etc/paths.d"); err == nil {
			for _, item := range items { // in name order
				paths = append(paths, pathLines("/etc/paths.d/"+item.Name())...)
			}
		}
		if len(paths) > 0 {
			env["PATH"] = strings.Join(append(paths, strings.Split(env["PATH"], ":")...), ":")
		}
	} else {
		// What a login reads there. A login over ssh has usually applied it already.
		for name, value := range environmentFile("/etc/environment") {
			if env[name] == "" {
				env[name] = value
			}
		}
	}
	if strings.Trim(env["PATH"], ":") == "" {
		env["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
	}
	env["PATH"] = strings.Trim(env["PATH"], ":")

	env["TERM"] = "xterm-256color"
	env["COLORTERM"] = "truecolor"
	env["TERM_PROGRAM"] = "Swiftty"
	if env["LANG"] == "" && env["LC_ALL"] == "" && lang != "" {
		env["LANG"] = lang
	}
	if env["HOME"] == "" {
		env["HOME"], _ = os.UserHomeDir()
	}
	if me, err := user.Current(); err == nil {
		for _, name := range []string{"USER", "LOGNAME"} {
			if env[name] == "" {
				env[name] = me.Username
			}
		}
	}
	// Programs start "the user's shell" for a subshell (an editor's :sh): keep theirs.
	if env["SHELL"] == "" {
		env["SHELL"] = shell.path
	}
	return cleanEnv(env)
}

// pathLines reads a file with one folder per line.
func pathLines(file string) []string {
	data, err := os.ReadFile(file)
	if err != nil {
		return nil
	}
	var out []string
	for _, line := range strings.Split(string(data), "\n") {
		if line = strings.TrimSpace(line); line != "" && !strings.HasPrefix(line, "#") {
			out = append(out, line)
		}
	}
	return out
}

// environmentFile reads NAME=value lines (values may be quoted), as /etc/environment has them.
func environmentFile(file string) map[string]string {
	out := map[string]string{}
	data, err := os.ReadFile(file)
	if err != nil {
		return out
	}
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimPrefix(strings.TrimSpace(line), "export ")
		eq := strings.IndexByte(line, '=')
		if eq <= 0 || strings.HasPrefix(line, "#") || !isName(line[:eq]) {
			continue
		}
		value := strings.TrimSpace(line[eq+1:])
		if len(value) >= 2 && (value[0] == '"' || value[0] == '\'') && value[len(value)-1] == value[0] {
			value = value[1 : len(value)-1]
		}
		out[line[:eq]] = value
	}
	return out
}

// readRC applies the startup file's statements to the shell and returns what was wrong
// with the ones it couldn't use. Where a statement ends is the tokenizer's to say: at a
// line break, unless that is inside quotes (a value of several lines is one statement).
func (s *Shell) readRC(text string) []string {
	var problems []string
	src := read(text)
	line := 1
	for at := 0; at < len(src.chars); {
		t := s.scan(src, at, true)
		p := s.planTokens(src, t, map[string]bool{})
		problem := ""
		switch {
		case p.Action == "empty": // a blank line, or only a comment
		case p.Action == "assign":
			for k, v := range p.assign {
				s.Env[k] = v
			}
		case p.Action == "builtin" && settings[p.Name]:
			if n := s.set(p); n.Error {
				problem = n.Text
			}
		case p.Action == "incomplete":
			problem = p.Message
			// A quote that never closes has taken the rest of the file with it.
			if _, rest, more := strings.Cut(string(src.chars[at:]), "\n"); t.runsOn && more && strings.TrimSpace(rest) != "" {
				problem += " (nothing after this line was read)"
			}
		default:
			problem = "only export, unset, alias, unalias and NAME=value lines work here"
		}
		if problem != "" {
			problems = append(problems, RCName+" line "+strconv.Itoa(line)+": "+problem)
		}
		for _, c := range src.chars[at:t.next] {
			if c == '\n' {
				line++
			}
		}
		at = t.next
	}
	return problems
}

// Variables that say where and how a shell runs, not what the user set up.
var notSetup = map[string]bool{"PATH": true, "HOME": true, "USER": true, "LOGNAME": true, "SHELL": true, "TERM": true,
	"TERM_PROGRAM": true, "TERM_PROGRAM_VERSION": true, "TERM_SESSION_ID": true, "COLORTERM": true, "TMPDIR": true,
	"DISPLAY": true, "WINDOWID": true, "COMMAND_MODE": true, "SECURITYSESSIONID": true, "LaunchInstanceID": true,
	"MAIL": true, "MOTD_SHOWN": true, "PS1": true, "PS2": true, "PROMPT": true, "RPROMPT": true, "ZDOTDIR": true,
	"COLUMNS": true, "LINES": true, "HISTFILE": true, "HISTSIZE": true, "SAVEHIST": true}

var notSetupPrefixes = []string{"SSH_", "XPC_", "__CF", "XDG_SESSION", "XDG_RUNTIME", "DBUS_", "ITERM_", "P9K_", "_P9K_",
	"ZSH", "BASH", "LC_TERMINAL", "VSCODE_", "GHOSTTY_", "KITTY_", "WEZTERM_", "WARP_"}

// A name Swiftty's own alias line can carry: nothing its command language, or a shell's,
// reads as syntax.
func plainName(name string) bool {
	return name != "" && !strings.ContainsAny(name, " \t\r\n|&;<>()$`\"'\\*?=~#{}[]")
}

// rcText writes a startup file that sets up what a shell's own startup files did: the
// folders it added to the PATH, the variables it set and its aliases.
func rcText(base map[string]string, found *snapshot, shell string) string {
	var out strings.Builder
	out.WriteString("# Swiftty's startup file: read when a tab opens on this machine.\n")
	out.WriteString("# Brought over from " + shell + " on " + time.Now().Format("2006-01-02") + ".\n")

	known := map[string]bool{}
	for _, dir := range strings.Split(base["PATH"], ":") {
		known[dir] = true
	}
	var added []string
	for _, dir := range unique(strings.Split(found.env["PATH"], ":")) {
		if dir != "" && !known[dir] {
			added = append(added, dir)
		}
	}
	home := found.env["HOME"]
	// A value as the file has it: "~" for the home folder (readable, and right for whoever's
	// home it is), plain when nothing in it needs quotes.
	written := func(value string) string {
		switch {
		case value == "" || !plainName(value):
			return quote(value)
		case home != "" && home != "/" && strings.HasPrefix(value, home+"/"):
			return "~" + value[len(home):]
		}
		return value
	}
	if len(added) > 0 {
		out.WriteString("\n# Where programs are looked for\n")
		// Last line first in the PATH: write them in reverse, so the order comes out as it was.
		for i := len(added) - 1; i >= 0; i-- {
			out.WriteString("export PATH=" + written(added[i]) + ":$PATH\n")
		}
	}

	var names []string
next:
	for name, value := range found.env {
		if notSetup[name] || base[name] == value || !isName(name) {
			continue
		}
		for _, prefix := range notSetupPrefixes {
			if strings.HasPrefix(name, prefix) {
				continue next
			}
		}
		names = append(names, name)
	}
	sort.Strings(names)
	if len(names) > 0 {
		out.WriteString("\n# Variables\n")
		for _, name := range names {
			out.WriteString("export " + name + "=" + written(found.env[name]) + "\n")
		}
	}

	names = nil
	for name, value := range found.aliases {
		// Not the two zsh itself comes with.
		if (name == "run-help" && value == "man") || (name == "which-command" && value == "whence") {
			continue
		}
		if plainName(name) && !strings.HasPrefix(name, "-") {
			names = append(names, name)
		}
	}
	sort.Strings(names)
	if len(names) > 0 {
		out.WriteString("\n# Aliases\n")
		for _, name := range names {
			out.WriteString("alias " + name + "=" + quote(found.aliases[name]) + "\n")
		}
	}
	return out.String()
}
