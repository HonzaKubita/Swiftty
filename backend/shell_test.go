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
		Env:       map[string]string{"PATH": "/bin:/usr/bin:" + dir + "/bin2", "HOME": "/home/me", "NAME": "two words"},
		Aliases:   map[string]string{"ll": "ls -l", "both": "ls | wc"},
		Functions: map[string]bool{"conda": true}}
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
		"ls | wc":             {"shell", "a pipe"},
		"ls > out":            {"shell", "redirection"},
		"make && make test":   {"shell", "several commands"},
		"echo $(date)":        {"shell", "command substitution"},
		"conda activate base": {"shell", "a shell function"},
		"source x.sh":         {"shell", "a shell command"},
		"both":                {"shell", "an alias that needs it"},
		"echo 'open":          {"incomplete", "Missing closing '"},
		"nosuchprogram x":     {"notFound", "No program called nosuchprogram"},
		"./notes.txt":         {"notFound", "Not a program (no permission to run it)"},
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
	// Quoting the name asks for the program itself.
	expect(t, s.plan("'ll'").Action, "notFound")
	p = s.plan("cd 'sub dir'")
	expect(t, []any{p.Action, p.Name, p.args}, []any{"builtin", "cd", []string{"sub dir"}})
	// A folder by itself means "go there".
	p = s.plan(`./sub\ dir`)
	expect(t, []any{p.Action, p.Name, p.args}, []any{"builtin", "cd", []string{"./sub dir"}})
	expect(t, s.plan("export A=1 B=$NAME").args, []string{"A=1", "B=two words"})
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
		line := "cd /usr && export SWIFT_TEST='a b'; false"
		if b.name == "zsh" {
			line = "cd /usr && export SWIFT_TEST='a b' && alias hi='echo hi' && greet() { :; }; false"
		}
		path, args, env := b.command(line, dir,
			map[string]string{"PATH": "/a:/usr/bin:/bin:/a", "HOME": "/var/empty", "ZDOTDIR": "/var/empty", "GIVEN": "1"}, false)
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
		if b.name == "zsh" {
			expect(t, []any{snap.aliases["hi"], snap.functions["greet"]}, []any{"echo hi", true})
		}
	}
}
