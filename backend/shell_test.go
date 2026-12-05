package main

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

// A folder with a few files and a program, and a shell standing in it.
func fixture(t *testing.T) *Shell {
	dir, _ := filepath.EvalSymlinks(t.TempDir())
	os.MkdirAll(dir+"/sub dir", 0o755)
	os.MkdirAll(dir+"/bin2", 0o755)
	for _, name := range []string{"a.log", "b.log", "notes.txt", ".hidden.log"} {
		os.WriteFile(dir+"/"+name, nil, 0o644)
	}
	os.WriteFile(dir+"/tool", []byte("#!/bin/sh\n"), 0o755)
	os.WriteFile(dir+"/bin2/ls", []byte("#!/bin/sh\n"), 0o755)
	return &Shell{Cwd: dir, LastExit: 3, Chosen: map[string]string{},
		Env:     map[string]string{"PATH": "/bin:/usr/bin:" + dir + "/bin2", "HOME": "/home/me", "NAME": "two words"},
		Aliases: map[string]string{"ll": "ls -l", "both": "ls | wc"}}
}

func words(s *Shell, text string) []string {
	var out []string
	for _, w := range s.tokenize(text).words {
		out = append(out, w.text)
	}
	return out
}

func expect(t *testing.T, got, want any) {
	t.Helper()
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %#v, want %#v", got, want)
	}
}

func TestWords(t *testing.T) {
	s := fixture(t)
	expect(t, words(s, `echo "a b" 'c $NAME' d\ e`), []string{"echo", "a b", "c $NAME", "d e"})
	// Like zsh: a variable stays one word, whatever is in it.
	expect(t, words(s, `echo $NAME "${NAME}!" $? $MISSING. ~ ~/x a~`),
		[]string{"echo", "two words", "two words!", "3", ".", "/home/me", "/home/me/x", "a~"})
	expect(t, words(s, "echo $ 5$"), []string{"echo", "$", "5$"})
}

func TestRunsPrograms(t *testing.T) {
	s := fixture(t)
	p := s.plan("ls -l 'sub dir'")
	expect(t, []any{p.Action, p.Path, p.args}, []any{"run", "/bin/ls", []string{"-l", "sub dir"}})
	p = s.plan("LANG=C ls")
	expect(t, []any{p.Action, p.env["LANG"], s.Env["LANG"]}, []any{"run", "C", ""})
	p = s.plan("./tool x")
	expect(t, []any{p.Action, p.Path, p.args}, []any{"run", s.Cwd + "/tool", []string{"x"}})
	p = s.plan("FOO=1 BAR='2 3'")
	expect(t, []any{p.Action, p.assign}, []any{"assign", map[string]string{"FOO": "1", "BAR": "2 3"}})
	expect(t, s.plan("   ").Action, "empty")
}

func TestFileNames(t *testing.T) {
	s := fixture(t)
	p := s.plan("ls *.log '*.log' nothing*")
	expect(t, p.args, []string{"a.log", "b.log", "*.log", "nothing*"})
	expect(t, p.Globbed, 2)
	expect(t, s.plan("ls .*.log").args, []string{".hidden.log"})
}

func TestLeavesTheRestToAShell(t *testing.T) {
	s := fixture(t)
	for text, want := range map[string][2]string{
		"ls | wc":           {"shell", "a pipe"},
		"ls > out":          {"shell", "redirection"},
		"make && make test": {"shell", "several commands"},
		"echo $(date)":      {"shell", "command substitution"},
		"source x.sh":       {"shell", "a shell command"},
		"both":              {"shell", "an alias that needs it"},
		"echo 'open":        {"incomplete", "Missing closing '"},
		"nosuchprogram x":   {"notFound", "No program called nosuchprogram"},
		"./notes.txt":       {"notFound", "Not a program (no permission to run it)"},
	} {
		p := s.plan(text)
		expect(t, [2]string{p.Action, p.Message}, want)
	}
	expect(t, s.plan(`echo 'a | b' "c > d"`).args, []string{"a | b", "c > d"})
}

func TestAliasesAndBuiltins(t *testing.T) {
	s := fixture(t)
	p := s.plan("ll *.txt")
	expect(t, []any{p.Action, p.Path, p.args, p.Alias}, []any{"run", "/bin/ls", []string{"-l", "notes.txt"}, "ls -l"})
	// Quotes don't change what a name means.
	expect(t, s.plan("'ll'").Alias, "ls -l")
	p = s.plan("cd 'sub dir'")
	expect(t, []any{p.Action, p.Name, p.args}, []any{"builtin", "cd", []string{"sub dir"}})
	// A folder by itself means "go there".
	p = s.plan(`./sub\ dir`)
	expect(t, []any{p.Action, p.Name, p.args}, []any{"builtin", "cd", []string{"./sub dir"}})
	expect(t, s.plan("export A=1 B=$NAME").args, []string{"A=1", "B=two words"})
	p = s.plan("alias gs='git status'")
	expect(t, []any{p.Action, p.Name, p.args}, []any{"builtin", "alias", []string{"gs=git status"}})
	expect(t, []any{s.set(p).Text, s.plan("gs").Alias}, []any{"Alias gs", "git status"})
}

func TestCyclesSameNamedPrograms(t *testing.T) {
	s := fixture(t)
	p := s.plan("ls")
	expect(t, p.Choices, []string{"/bin/ls", s.Cwd + "/bin2/ls"})
	expect(t, []any{p.Choice, p.Path}, []any{0, "/bin/ls"})
	p = s.cycle("ls -l")
	expect(t, []any{p.Choice, p.Path}, []any{1, s.Cwd + "/bin2/ls"})
	// The choice stays for the tab, until cycled again.
	expect(t, s.plan("ls x").Path, s.Cwd+"/bin2/ls")
	expect(t, s.cycle("ls").Path, "/bin/ls")
	// One program: nothing to choose between.
	expect(t, s.plan("cat").Choices, []string(nil))
}

func TestCyclesBetweenAnAliasSwifttysOwnAndPrograms(t *testing.T) {
	s := fixture(t)
	os.WriteFile(s.Cwd+"/bin2/edit", []byte("#!/bin/sh\n"), 0o755)
	os.WriteFile(s.Cwd+"/bin2/ll", []byte("#!/bin/sh\n"), 0o755)
	// Swiftty's own edit comes before a program of that name; Option-Tab moves on to the program.
	p := s.plan("edit notes.txt")
	expect(t, []any{p.Action, p.Choices, p.Choice}, []any{"builtin", []string{"builtin", s.Cwd + "/bin2/edit"}, 0})
	p = s.cycle("edit notes.txt")
	expect(t, []any{p.Action, p.Path, p.Choice}, []any{"run", s.Cwd + "/bin2/edit", 1})
	expect(t, s.plan("edit other").Action, "run")
	expect(t, s.cycle("edit").Action, "builtin")
	// The same for an alias and the program it hides.
	p = s.plan("ll")
	expect(t, []any{p.Action, p.Path, p.Alias, p.Choices}, []any{"run", "/bin/ls", "ls -l", []string{"alias", s.Cwd + "/bin2/ll"}})
	p = s.cycle("ll")
	expect(t, []any{p.Action, p.Path, p.Alias, p.Choice}, []any{"run", s.Cwd + "/bin2/ll", "", 1})
	// An alias for a name with several programs: the choice is between those.
	s.Aliases["l"] = "ls -a"
	p = s.plan("l")
	expect(t, []any{p.Choices, p.Alias}, []any{[]string{"/bin/ls", s.Cwd + "/bin2/ls"}, "ls -a"})
	expect(t, s.cycle("l").Path, s.Cwd+"/bin2/ls")
}

func TestSpansCountUTF16(t *testing.T) {
	s := fixture(t)
	spans := s.plan(`ls -l "é😀 $NAME" | wc`).Spans
	for _, want := range []Span{{6, 11, "string"}, {11, 5, "variable"}, {18, 1, "syntax"}} {
		found := false
		for _, span := range spans {
			found = found || span == want
		}
		if !found {
			t.Errorf("missing %v in %v", want, spans)
		}
	}
}

func TestShellHandsItsStateBack(t *testing.T) {
	for _, b := range []bridge{{"zsh", "/bin/zsh"}, {"bash", "/bin/bash"}, {"sh", "/bin/sh"}} {
		dir := t.TempDir()
		// The tab's aliases work inside the shell; the shell's own startup files aren't read.
		path, args, env := b.command("cd /usr && export SWIFT_TEST='a b'; fail", dir,
			map[string]string{"PATH": "/a:/usr/bin:/bin:/a", "HOME": "/var/empty", "GIVEN": "1"},
			map[string]string{"fail": "false", "it's": "skipped"})
		cmd := &execCmd{path, args, env}
		if code := cmd.run(); code != 1 {
			t.Errorf("%s: exit code %d", b.name, code)
		}
		snap := readSnapshot(dir)
		if snap == nil {
			t.Fatalf("%s: no state", b.name)
		}
		expect(t, []string{snap.cwd, snap.env["SWIFT_TEST"], snap.env["GIVEN"], snap.env["PATH"], snap.env["SWIFTTY_COMMAND"], snap.env["PWD"]},
			[]string{"/usr", "a b", "1", "/a:/usr/bin:/bin", "", ""})
	}
}

func TestStartupFile(t *testing.T) {
	s := fixture(t)
	problems := s.readRC(`# a comment

export PATH=/opt/tools/bin:$PATH EDITOR=vi
export GOPATH=~/go
LIST=~/a:~/b
alias gs='git status'  
alias both
unset NAME
ls | wc
echo "open
`)
	expect(t, []string{s.Env["PATH"][:20], s.Env["EDITOR"], s.Env["GOPATH"], s.Env["LIST"], s.Aliases["gs"]},
		[]string{"/opt/tools/bin:/bin:", "vi", "/home/me/go", "/home/me/a:/home/me/b", "git status"})
	if _, still := s.Env["NAME"]; still {
		t.Errorf("unset didn't remove NAME")
	}
	expect(t, problems, []string{
		".swifttyrc line 9: only export, unset, alias, unalias and NAME=value lines work here",
		`.swifttyrc line 10: Missing closing "`,
	})
}

func TestBringsAShellsSetupOver(t *testing.T) {
	base := map[string]string{"PATH": "/usr/bin:/bin", "HOME": "/home/me", "LANG": "C", "TERM": "xterm"}
	found := &snapshot{
		env: map[string]string{"PATH": "/home/me/.cargo/bin:/opt/homebrew/bin:/usr/bin:/bin", "HOME": "/home/me", "LANG": "C",
			"TERM": "dumb", "EDITOR": "nvim", "GOPATH": "/home/me/go", "MSG": "it's", "SSH_AUTH_SOCK": "/x", "ZSH": "/y"},
		aliases: map[string]string{"ll": "ls -alF", "..": "cd ..", "a b": "skipped", "say": "echo 'hi'"},
	}
	text := rcText(base, found, "zsh")
	s := &Shell{Cwd: "/", Chosen: map[string]string{}, Aliases: map[string]string{}, Env: map[string]string{}}
	for k, v := range base {
		s.Env[k] = v
	}
	// What was written reads back as what the shell had.
	expect(t, s.readRC(text), []string(nil))
	expect(t, []string{s.Env["PATH"], s.Env["EDITOR"], s.Env["GOPATH"], s.Env["MSG"], s.Env["TERM"], s.Env["ZSH"]},
		[]string{"/home/me/.cargo/bin:/opt/homebrew/bin:/usr/bin:/bin", "nvim", "/home/me/go", "it's", "xterm", ""})
	expect(t, s.Aliases, map[string]string{"ll": "ls -alF", "..": "cd ..", "say": "echo 'hi'"})
}
