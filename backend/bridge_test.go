package main

import (
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// The shells this machine has, each as the bridge would start it. One that is missing is
// passed over: no Linux has to have a zsh, no Mac a dash.
func eachShell(t *testing.T, try func(t *testing.T, b bridge)) {
	found := 0
	for _, b := range []bridge{{"zsh", "/bin/zsh"}, {"zsh", "/usr/bin/zsh"}, {"bash", "/bin/bash"}, {"bash", "/usr/bin/bash"},
		{"sh", "/bin/sh"}, {"sh", "/bin/dash"}, {"sh", "/usr/bin/dash"}} {
		if !isProgram(b.path) {
			continue
		}
		found++
		t.Run(b.path, func(t *testing.T) { try(t, b) })
	}
	if found == 0 {
		t.Skip("no shell to try")
	}
}

// Runs a line the way a tab would, without the terminal, and returns how the shell ended
// and what it handed back.
func bridged(t *testing.T, b bridge, line string, aliases map[string]string) (int, *snapshot) {
	t.Helper()
	dir := t.TempDir()
	path, args, env, err := b.command(line, dir,
		map[string]string{"PATH": "/a:/usr/bin:/bin:/a", "HOME": "/var/empty", "GIVEN": "1"}, aliases)
	if err != nil {
		t.Fatal(err)
	}
	code := (&execCmd{path, args, env}).run()
	snap, err := readSnapshot(dir)
	if err != nil {
		t.Fatal(err)
	}
	return code, snap
}

func TestShellHandsItsStateBack(t *testing.T) {
	eachShell(t, func(t *testing.T, b bridge) {
		// The tab's aliases work inside the shell; the shell's own startup files aren't read.
		code, snap := bridged(t, b, "cd /usr && export SWIFT_TEST='a b'; fail", map[string]string{"fail": "false", "it's": "skipped"})
		if snap == nil {
			t.Fatal("no state")
		}
		expect(t, code, 1)
		expect(t, []string{snap.cwd, snap.env["SWIFT_TEST"], snap.env["GIVEN"], snap.env["PATH"], snap.env["SWIFTTY_COMMAND"], snap.env["PWD"]},
			[]string{"/usr", "a b", "1", "/a:/usr/bin:/bin", "", ""})
	})
}

// However a line ends the shell, what the shell knew by then comes back.
func TestStateComesBackHoweverTheLineEnds(t *testing.T) {
	eachShell(t, func(t *testing.T, b bridge) {
		for _, c := range []struct {
			line string
			code int
		}{
			{"cd /usr; export SWIFT_TEST=1; exit 3", 3},
			{"cd /usr; export SWIFT_TEST=1; (exit 4)", 4},
			{"cd /usr; export SWIFT_TEST=1; f() { exit 5; }; f", 5},
			// A signal that ends the shell: -1 is how the test's helper says "by a signal".
			{"cd /usr; export SWIFT_TEST=1; kill -TERM $$; echo not reached", -1},
			{"cd /usr; export SWIFT_TEST=1; kill -INT $$; echo not reached", -1},
		} {
			code, snap := bridged(t, b, c.line, nil)
			if snap == nil {
				t.Errorf("%q: no state", c.line)
				continue
			}
			expect(t, []any{c.line, code, snap.cwd, snap.env["SWIFT_TEST"]}, []any{c.line, c.code, "/usr", "1"})
		}
		// After exec there is no shell left to say anything: nothing comes back, and that is no error.
		code, snap := bridged(t, b, "cd /usr; exec /bin/sh -c 'exit 6'", nil)
		expect(t, []any{code, snap}, []any{6, (*snapshot)(nil)})
	})
}

// An alias of the tab's can't take the place of a word the bridge itself relies on.
func TestAliasesDoNotReachTheBridgesOwnWords(t *testing.T) {
	hostile := map[string]string{}
	for _, name := range []string{"eval", "printf", "command", "exit", "trap", "kill", "alias", "unset", "env", "cd", "__swiftty_save", "__swiftty_end"} {
		hostile[name] = "echo hijacked;"
	}
	hostile["fail"] = "false"
	eachShell(t, func(t *testing.T, b bridge) {
		code, snap := bridged(t, b, "export SWIFT_TEST=1; fail", hostile)
		if snap == nil {
			t.Fatal("no state")
		}
		expect(t, []any{code, snap.env["SWIFT_TEST"], snap.cwd != ""}, []any{1, "1", true})
	})
}

func TestStateIsOnlyTakenWhole(t *testing.T) {
	dir := t.TempDir()
	// Folder and variables without the last word: the shell didn't finish writing.
	os.WriteFile(dir+"/env", []byte("A=1\x00"), 0o600)
	os.WriteFile(dir+"/cwd", []byte("/usr"), 0o600)
	snap, err := readSnapshot(dir)
	expect(t, []any{snap, err}, []any{(*snapshot)(nil), nil})
	os.WriteFile(dir+"/done", nil, 0o600)
	snap, err = readSnapshot(dir)
	expect(t, []any{snap.cwd, snap.env, err}, []any{"/usr", map[string]string{"A": "1"}, nil})
	// A shell that can't say where it is still hands its variables back.
	os.Remove(dir + "/cwd")
	snap, err = readSnapshot(dir)
	expect(t, []any{snap.cwd, snap.env, err}, []any{"", map[string]string{"A": "1"}, nil})
	// Done, and no variables, is not something a shell leaves: that is said.
	os.Remove(dir + "/env")
	if _, err = readSnapshot(dir); err == nil {
		t.Error("a missing env file went unnoticed")
	}
}

// What the shell knew comes back also when it has lost track of its own folder.
func TestStateComesBackWithoutAFolder(t *testing.T) {
	eachShell(t, func(t *testing.T, b bridge) {
		code, snap := bridged(t, b, "export SWIFT_TEST=1; unset PWD; (exit 2)", nil)
		if snap == nil {
			t.Fatal("no state")
		}
		expect(t, []any{code, snap.cwd, snap.env["SWIFT_TEST"]}, []any{2, "", "1"})
	})
}

// ⌃C and Stop reach the whole process group the shell leads: the shell, what it runs,
// and the copies of itself that run parts of a pipeline (in zsh these keep the shell's
// traps). The line must end as the signal says, at once, and what comes back must be
// what the shell itself knew, not what a copy made of it.
func TestASignalToTheWholeGroupEndsTheLine(t *testing.T) {
	long := " 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30"
	lines := []string{
		"cd /usr; echo ready; sleep 60; echo after",
		"cd /usr; echo ready; for i in" + long + "; do cd /; sleep 2; done | cat; echo after",
		"cd /usr; echo ready; { cd /; sleep 30; sleep 30; } | cat; echo after",
		"cd /usr; echo ready; f() { cd /; sleep 30; sleep 30; }; f | cat; echo after",
		// A child that doesn't give in: every shell waits for it before it gives in itself.
		"cd /usr; echo ready; /bin/sh -c 'trap \"\" INT TERM; sleep 1'; echo after",
	}
	if !isProgram("/usr/bin/pgrep") {
		t.Skip("no pgrep to see when a line is under way")
	}
	// A signal means something definite only once the line's sleep is running: one that
	// comes while a shell is starting a program reaches the shell and not the program,
	// with any shell.
	sleeping := func(group int) bool {
		return exec.Command("/usr/bin/pgrep", "-g", strconv.Itoa(group), "-x", "sleep").Run() == nil
	}
	eachShell(t, func(t *testing.T, b bridge) {
		for _, line := range lines {
			for _, sig := range []syscall.Signal{syscall.SIGINT, syscall.SIGTERM} {
				dir := t.TempDir()
				path, args, env, err := b.command(line, dir, map[string]string{"PATH": "/usr/bin:/bin", "HOME": "/var/empty"}, nil)
				if err != nil {
					t.Fatal(err)
				}
				cmd := exec.Command(path, args...)
				cmd.Env = envList(env)
				cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
				said, err := cmd.StdoutPipe()
				if err != nil {
					t.Fatal(err)
				}
				if err := cmd.Start(); err != nil {
					t.Fatal(err)
				}
				group := cmd.Process.Pid
				first := make([]byte, len("ready\n"))
				if _, err := io.ReadFull(said, first); err != nil || string(first) != "ready\n" {
					t.Fatalf("%q: the line didn't get going: %q %v", line, first, err)
				}
				for began := time.Now(); !sleeping(group) && time.Since(began) < 10*time.Second; time.Sleep(5 * time.Millisecond) {
				}
				syscall.Kill(-group, sig)
				// Far less than any of the lines takes by itself.
				unstuck := time.AfterFunc(10*time.Second, func() { syscall.Kill(-group, syscall.SIGKILL) })
				rest, _ := io.ReadAll(said)
				cmd.Wait()
				if !unstuck.Stop() {
					t.Errorf("%q: %v didn't end the line", line, sig)
				}
				syscall.Kill(-group, syscall.SIGKILL) // whatever the line left behind
				snap, err := readSnapshot(dir)
				if err != nil || snap == nil {
					t.Errorf("%q, %v: no state (%v)", line, sig, err)
					continue
				}
				expect(t, []any{line, sig, snap.cwd}, []any{line, sig, "/usr"})
				// Nothing after the signal ran, but for bash after a ⌃C that was the child's
				// to deal with: it alone goes on then.
				if string(rest) != "" && !(sig == syscall.SIGINT && line == lines[len(lines)-1]) {
					t.Errorf("%q, %v: the line went on: %q", line, sig, rest)
				}
			}
		}
	})
}

func TestPicksTheUsersShell(t *testing.T) {
	bin := t.TempDir()
	program := func(name string) string {
		path := filepath.Join(bin, name)
		if err := os.WriteFile(path, []byte("#!/bin/sh\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		return path
	}
	other := t.TempDir()
	os.WriteFile(filepath.Join(other, "bash"), []byte("#!/bin/sh\n"), 0o755)
	os.WriteFile(filepath.Join(other, "zsh"), []byte("not a program"), 0o644)
	// The user's own shell, when it is one of the two.
	expect(t, findBridge(map[string]string{"SHELL": program("bash"), "PATH": other}), bridge{"bash", bin + "/bash"})
	expect(t, findBridge(map[string]string{"SHELL": program("zsh"), "PATH": other}), bridge{"zsh", bin + "/zsh"})
	// Another shell, or one that isn't there: zsh, then bash, wherever the PATH has them.
	expect(t, findBridge(map[string]string{"SHELL": program("fish"), "PATH": "relative:" + other}), bridge{"bash", other + "/bash"})
	expect(t, findBridge(map[string]string{"SHELL": bin + "/gone/zsh", "PATH": bin + ":" + other}), bridge{"zsh", bin + "/zsh"})
	expect(t, loginShell(map[string]string{"SHELL": "zsh", "PATH": other}), bridge{"bash", other + "/bash"})
	// Neither: sh, and nothing to bring a setup over from.
	empty := t.TempDir()
	expect(t, findBridge(map[string]string{"PATH": empty}), bridge{"sh", "/bin/sh"})
	expect(t, loginShell(map[string]string{"PATH": empty}), bridge{})
	os.WriteFile(filepath.Join(empty, "sh"), []byte("#!/bin/sh\n"), 0o755)
	expect(t, findBridge(map[string]string{"PATH": "relative:" + empty, "SHELL": empty + "/sh"}), bridge{"sh", empty + "/sh"})
}

func TestAliasNamesAShellWouldRefuseAreLeftOut(t *testing.T) {
	aliases := map[string]string{"a/b": "x", "ok": "y", "-dash": "z", "sp ace": "w"}
	written := func(name string) string {
		dir := t.TempDir()
		if _, _, _, err := (bridge{name, "/bin/" + name}).command("true", dir, map[string]string{}, aliases); err != nil {
			t.Fatal(err)
		}
		data, _ := os.ReadFile(dir + "/aliases")
		return string(data)
	}
	expect(t, written("zsh"), "\\alias a/b='x'\n\\alias ok='y'\n")
	expect(t, written("bash"), "shopt -s expand_aliases\n\\alias ok='y'\n")
	expect(t, written("sh"), "\\alias ok='y'\n")
	// A state folder that can't be written is an error, not a line run without its aliases.
	if _, _, _, err := (bridge{"sh", "/bin/sh"}).command("true", "/nonexistent/swiftty", nil, aliases); err == nil {
		t.Error("an unwritable state folder went unnoticed")
	}
}

// The setup of a login shell comes over: its variables and its aliases, whatever the
// aliases are called and however many lines they have.
func TestBringsASetupOverFromTheShellItself(t *testing.T) {
	setup := `export SWIFT_EDITOR='nano -w'
alias gs='git status'
alias say='echo '\''hi'\'' there'
alias lines='echo a
echo b'
alias printf='echo hijacked'
alias eval='echo hijacked'
alias print='echo hijacked'
`
	for _, b := range []bridge{{"zsh", "/bin/zsh"}, {"zsh", "/usr/bin/zsh"}, {"bash", "/bin/bash"}, {"bash", "/usr/bin/bash"}} {
		if !isProgram(b.path) {
			continue
		}
		t.Run(b.path, func(t *testing.T) {
			home, _ := filepath.EvalSymlinks(t.TempDir())
			file := ".zshrc"
			if b.name == "bash" {
				file = ".bash_profile"
			}
			if err := os.WriteFile(filepath.Join(home, file), []byte(setup), 0o644); err != nil {
				t.Fatal(err)
			}
			base := map[string]string{"PATH": "/usr/bin:/bin", "HOME": home, "TERM": "dumb"}
			found, err := b.importSnapshot(base, home)
			if err != nil {
				t.Fatal(err)
			}
			expect(t, found.env["SWIFT_EDITOR"], "nano -w")
			for name, value := range map[string]string{"gs": "git status", "say": "echo 'hi' there", "lines": "echo a\necho b", "printf": "echo hijacked", "eval": "echo hijacked"} {
				expect(t, []string{name, found.aliases[name]}, []string{name, value})
			}
			for name := range found.env {
				if strings.HasPrefix(name, "SWIFTTY_") {
					t.Errorf("%s came over with the setup", name)
				}
			}
		})
	}
}

func TestAShellThatDoesNotWriteItsSetupDownIsAnError(t *testing.T) {
	// A "shell" that ends at once, having done nothing.
	if !isProgram("/usr/bin/true") && !isProgram("/bin/true") {
		t.Skip("no true")
	}
	path := "/usr/bin/true"
	if !isProgram(path) {
		path = "/bin/true"
	}
	home := t.TempDir()
	if _, err := (bridge{"zsh", path}).importSnapshot(map[string]string{"HOME": home}, home); err == nil {
		t.Error("an import that wrote nothing went unnoticed")
	}
}
