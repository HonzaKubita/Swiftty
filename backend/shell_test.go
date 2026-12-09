package main

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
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

func TestAnEmptyVariableIsNoArgument(t *testing.T) {
	s := fixture(t)
	s.Env["EMPTY"] = ""
	// Nothing comes of a variable with nothing in it, unless quotes make a word of it.
	expect(t, words(s, `ls $UNSET $EMPTY ${UNSET}`), []string{"ls"})
	expect(t, words(s, `ls "$UNSET" '' "${EMPTY}"x`), []string{"ls", "", "", "x"})
	expect(t, words(s, `$UNSET ls a$UNSET $UNSET$EMPTY ${UNSET}b`), []string{"ls", "a", "b"})
	expect(t, s.plan("ls $UNSET").args, []string(nil))
	expect(t, s.plan(`ls "$UNSET"`).args, []string{""})
	expect(t, s.plan("$UNSET").Action, "empty")
	// What was typed for a word still begins at the variable: an alias takes its place whole.
	p := s.plan("${UNSET}ll -a")
	expect(t, []any{p.Action, p.Path, p.args, p.Alias}, []any{"run", "/bin/ls", []string{"-l", "-a"}, "ls -l"})
	expect(t, s.plan("$UNSET=1").Action, "notFound")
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

func TestFileNamesAreWrittenAsTyped(t *testing.T) {
	s := fixture(t)
	dir := s.Cwd
	for _, folder := range []string{".git", "one", "one/.deep", "two"} {
		os.MkdirAll(dir+"/"+folder, 0o755)
		os.WriteFile(dir+"/"+folder+"/config", nil, 0o644)
	}
	os.WriteFile(dir+"/-rf", nil, 0o644)
	glob := func(line string) []string { return s.plan("ls " + line).args }
	// A hidden folder on the way is left out like a hidden file at the end.
	expect(t, glob("*/config"), []string{"one/config", "two/config"})
	expect(t, glob("*/*/config"), []string{"*/*/config"})
	expect(t, glob("one/.*/config"), []string{"one/.deep/config"})
	expect(t, glob(".*/config"), []string{".git/config"})
	// What stands in front of the pattern stays there.
	expect(t, glob("./-*"), []string{"./-rf"})
	expect(t, glob("./*.log"), []string{"./a.log", "./b.log"})
	expect(t, glob("one/../*.txt"), []string{"one/../notes.txt"})
	expect(t, glob(dir+"/*.txt"), []string{dir + "/notes.txt"})
	expect(t, glob(dir+"//one/../t?o/"), []string{dir + "/one/../two/"})
	expect(t, glob("*/"), []string{"bin2/", "one/", "sub dir/", "two/"})
	expect(t, glob("'sub dir'/../?.log"), []string{"sub dir/../a.log", "sub dir/../b.log"})
	s.Cwd = dir + "/one"
	expect(t, glob("../*.txt ../tw*/c*"), []string{"../notes.txt", "../two/config"})
	// A name that is only spelled out must be there.
	expect(t, glob("../*/nothing"), []string{"../*/nothing"})
}

func TestTheFolderIsKeptPlain(t *testing.T) {
	s := fixture(t)
	dir := s.Cwd
	expect(t, s.goTo(dir+"/sub dir/../bin2/").Error, false)
	expect(t, []string{s.Cwd, s.PrevCwd}, []string{dir + "/bin2", dir})
	expect(t, s.goTo("bin2").Error, true)
	expect(t, s.goTo(dir+"/notes.txt").Error, true)
	expect(t, s.Cwd, dir+"/bin2")
}

// What a shell would read as syntax and Swiftty's own language doesn't define goes to a
// shell; what only looks a little like it stays an ordinary argument.
func TestShellSyntaxGoesToAShell(t *testing.T) {
	s := fixture(t)
	for _, c := range []struct{ text, reason string }{
		{"echo ${NAME:-x}", "a parameter expansion"},
		{"echo ${#NAME}", "a parameter expansion"},
		{"echo ${NAME//o/0}", "a parameter expansion"},
		{`echo "${NAME%s}"`, "a parameter expansion"},
		{"echo $$", "a shell parameter"},
		{"echo $1", "a shell parameter"},
		{`echo "$@"`, "a shell parameter"},
		{"echo $#", "a shell parameter"},
		{"echo $!", "a shell parameter"},
		{"echo $((1+2))", "arithmetic"},
		{"echo $[1+2]", "arithmetic"},
		{`echo $'a\tb'`, "a $'…' string"},
		{"echo {a,b}", "a brace expansion"},
		{"cp file{,.bak}", "a brace expansion"},
		{"echo x{1..3}y", "a brace expansion"},
		{"echo {a,{b,c}}", "a brace expansion"},
		{"ls [ab]*.log", "a character class"},
		{"ls file[0-9]", "a character class"},
		{"ls [!a]x", "a character class"},
		{"ls ~root", "a ~name folder"},
		{"ls ~root/bin", "a ~name folder"},
		{"cd ~-", "a ~name folder"},
		{"FOO=~root/x ls", "a ~name folder"},
		{"ls # what is here", "a comment"},
		{"# a note\nls", "a comment"},
		{"echo $_", "a shell parameter"},
		{`echo "$_"`, "a shell parameter"},
		{"ls **/*.go", "a recursive pattern"},
		{"ls src/**", "a recursive pattern"},
		{"ls\npwd", "several lines"},
		{"! ls", "a shell command"},
	} {
		p := s.plan(c.text)
		expect(t, [3]string{c.text, p.Action, p.Message}, [3]string{c.text, "shell", c.reason})
	}
	for text, want := range map[string][]string{
		"find . -exec echo {} +":      {"find", ".", "-exec", "echo", "{}", "+"},
		"echo {a} {a, b} a{b {}}":     {"echo", "{a}", "{a,", "b}", "a{b", "{}}"},
		`echo '{a,b}' "{a,b}" \{a,b}`: {"echo", "{a,b}", "{a,b}", "{a,b}"},
		"[ -f notes.txt ]":            {"[", "-f", "notes.txt", "]"},
		"echo [ ] [] a]b":             {"echo", "[", "]", "[]", "a]b"},
		`echo '[ab]' \[ab]`:           {"echo", "[ab]", "[ab]"},
		"echo a#b x#":                 {"echo", "a#b", "x#"},
		`echo '#' \# "# no"`:          {"echo", "#", "#", "# no"},
		"echo a~b ~/x '~root'":        {"echo", "a~b", "/home/me/x", "~root"},
		`echo ~"root" 5$ $`:           {"echo", "~root", "5$", "$"},
		"echo \\\n  joined":           {"echo", "joined"},
	} {
		got := s.tokenize(text)
		expect(t, []any{text, got.stop, got.open, words(s, text)}, []any{text, "", "", want})
	}
	// A line that is only a comment is nothing to run, and needs no shell for that.
	for _, text := range []string{"# only a note", "  # it's nothing", "#"} {
		p := s.plan(text)
		expect(t, []string{text, p.Action, p.Message}, []string{text, "empty", ""})
	}
	// $_NAME is a variable like any other; ** in quotes is two stars.
	s.Env["_PRIVATE"] = "mine"
	expect(t, words(s, `echo $_PRIVATE ${_PRIVATE} '**' \*\*`), []string{"echo", "mine", "mine", "**", "**"})
	expect(t, s.plan("echo ${NAME").Message, "Missing closing }")
	expect(t, s.plan(`echo "${NAME`).Message, "Missing closing }")
	// The same holds for an alias: what it stands for is read as if it had been typed.
	s.Aliases["all"] = "ls {a,b}"
	expect(t, []string{s.plan("all").Action, s.plan("all").Message}, []string{"shell", "an alias that needs it"})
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

// The prompt's text is planned the way it will be read when it is run: without the blanks
// and line breaks around it. The colors still count from where the typed text starts.
func TestPlansTheLineAsItWillRun(t *testing.T) {
	s := fixture(t)
	p := s.asTyped("ls -l\n", s.plan)
	expect(t, []any{p.Action, p.Path, p.Spans}, []any{"run", "/bin/ls", []Span{{0, 2, "command"}, {3, 2, "option"}}})
	p = s.asTyped(" \t\n"+"ls '😀' -l  \r\n", s.plan)
	expect(t, []any{p.Action, p.args, p.Spans}, []any{"run", []string{"😀", "-l"}, []Span{{3, 2, "command"}, {11, 2, "option"}, {6, 4, "string"}}})
	expect(t, s.asTyped("  \n ", s.plan).Action, "empty")
	// What the line holds inside is as before.
	expect(t, s.asTyped("ls\npwd\n", s.plan).Message, "several lines")
	p = s.asTyped("  ls", s.cycle)
	expect(t, []any{p.Choice, p.Spans}, []any{1, []Span{{2, 2, "command"}}})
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

func TestExitCanTakeTheBackendOffAnotherMachine(t *testing.T) {
	s := fixture(t)
	said := func(line string) []any {
		remove, problem := s.leaving(s.plan(line).args)
		return []any{remove, problem}
	}
	expect(t, said("exit"), []any{false, ""})
	expect(t, said("exit 0"), []any{false, ""})
	expect(t, said("exit --remove-backend"), []any{true, ""})
	expect(t, s.plan("exit --remove-backend").Message, "Close the tab and remove Swiftty's backend from this machine")
	expect(t, said("exit --remove"), []any{false, "exit doesn't know --remove: exit --remove-backend"})
	// On the app's own machine the backend is the app's.
	s.OpensHosts = true
	expect(t, said("exit"), []any{false, ""})
	expect(t, said("exit --remove-backend"), []any{false, "Swiftty's backend is part of the app on this Mac: --remove-backend is for a tab on another machine"})
	expect(t, s.plan("exit --remove-backend").Message, "")
}

func TestALineThatCannotBeSetChangesNothing(t *testing.T) {
	s := fixture(t)
	expect(t, s.set(s.plan("export GOOD=1 2BAD=x ALSO=3")), note{Kind: "error", Text: "2BAD can't be a variable's name", Error: true})
	expect(t, []string{s.Env["GOOD"], s.Env["ALSO"]}, []string{"", ""})
	expect(t, s.set(s.plan("export GOOD=1 PLAIN ALSO=3")).Text, "Set GOOD, ALSO")
	expect(t, []string{s.Env["GOOD"], s.Env["ALSO"]}, []string{"1", "3"})

	expect(t, s.set(s.plan("alias one=1 two three=3")).Error, true)
	expect(t, s.set(s.plan("alias one=1 a/b=2")).Error, true)
	expect(t, s.Aliases, map[string]string{"ll": "ls -l", "both": "ls | wc"})
	expect(t, s.set(s.plan("alias ll")).Text, "ll means ls -l")
	expect(t, s.set(s.plan("alias")).Text, "2 aliases")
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

func TestStartupFileStatements(t *testing.T) {
	s := fixture(t)
	// A statement ends where its line does, unless quotes are open; a comment may follow one.
	problems := s.readRC("export GREETING='hello\nthere' # two lines\r\n" +
		"  alias show='echo \"a\n b\"'   \n" +
		"export AFTER=1#not-a-comment \\\n  MORE=2\n" +
		"export BRACES={a,b}\n" +
		"\n# the end")
	expect(t, []string{s.Env["GREETING"], s.Aliases["show"], s.Env["AFTER"], s.Env["MORE"]},
		[]string{"hello\nthere", "echo \"a\n b\"", "1#not-a-comment", "2"})
	// A line is counted where its statement starts, whatever came before it.
	expect(t, problems, []string{".swifttyrc line 7: only export, unset, alias, unalias and NAME=value lines work here"})
}

// One line that can't be used costs that line, not the file.
func TestAStartupFileGoesOnAfterALineItCannotUse(t *testing.T) {
	s := fixture(t)
	problems := s.readRC("export A=1\n" +
		"export B=${A\n" + // never closed: ends with its line
		"export C=3\n" +
		"export D=\"${A\"\n" + // the same inside quotes
		"ls | echo 'two\nlines' \"and\nmore\"  # isn't for here\n" + // a shell's line ends where a shell would end it
		"export E=5 \\\r\n  F=6\r\n" + // joined, also in a file from Windows
		"alias x=y\n" +
		"export G='open\n" +
		"export H=8\n")
	expect(t, []string{s.Env["A"], s.Env["B"], s.Env["C"], s.Env["D"], s.Env["E"], s.Env["F"], s.Aliases["x"], s.Env["G"], s.Env["H"]},
		[]string{"1", "", "3", "", "5", "6", "y", "", ""})
	expect(t, problems, []string{
		".swifttyrc line 2: Missing closing }",
		".swifttyrc line 4: Missing closing }",
		".swifttyrc line 5: only export, unset, alias, unalias and NAME=value lines work here",
		".swifttyrc line 11: Missing closing ' (nothing after this line was read)",
	})
	// At the prompt the same things are simply not finished yet.
	for text, want := range map[string]string{"echo ${A": "Missing closing }", `echo "${A"`: "Missing closing }", "echo 'a\nb": "Missing closing '", "echo \\": "Nothing after the backslash"} {
		p := s.plan(text)
		expect(t, []string{text, p.Action, p.Message}, []string{text, "incomplete", want})
	}
}

// What Swiftty writes for a shell's setup, it can read back: also values of several lines.
func TestWrittenStartupFileReadsBack(t *testing.T) {
	base := map[string]string{"PATH": "/usr/bin:/bin", "HOME": "/home/me"}
	found := &snapshot{
		env: map[string]string{"PATH": "/usr/bin:/bin", "HOME": "/home/me", "BANNER": "line one\nline 'two'\n\n# not a comment",
			"BRACES": "{a,b}", "CLASS": "[ab]", "HASH": "#x", "TAB": "a\tb", "TILDE": "~root"},
		aliases: map[string]string{"motd": "printf '%s\\n' \"one\ntwo\"", "g": "git"},
	}
	text := rcText(base, found, "zsh")
	s := &Shell{Cwd: "/", Chosen: map[string]string{}, Aliases: map[string]string{}, Env: map[string]string{"PATH": "/usr/bin:/bin", "HOME": "/home/me"}}
	expect(t, s.readRC(text), []string(nil))
	expect(t, s.Env, found.env)
	expect(t, s.Aliases, found.aliases)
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

func TestSshThatOnlyNamesAHostIsTheAppsOwn(t *testing.T) {
	for line, want := range map[string]string{
		"devbox":                  "devbox",
		"me@devbox":               "me@devbox",
		"-p 2222 me@devbox":       "me@devbox:2222",
		"me@devbox -p 2222":       "me@devbox:2222",
		"-p 22 me@2001:db8::1":    "me@[2001:db8::1]:22",
		"ssh://me@devbox:2222":    "ssh://me@devbox:2222",
		"":                        "",
		"me@devbox ls":            "",
		"-v me@devbox":            "",
		"-p me@devbox":            "",
		"-p 0 me@devbox":          "",
		"-p 22 -p 23 me@devbox":   "",
		"-p 22 ssh://me@devbox":   "",
		"-L 8080:localhost:80 me": "",
	} {
		got, plain := sshDestination(strings.Fields(line))
		expect(t, []any{line, got, plain}, []any{line, want, want != ""})
	}

	s := &Shell{Cwd: "/", Chosen: map[string]string{}, Aliases: map[string]string{}, Env: map[string]string{"PATH": "/usr/bin:/bin"}}
	// On a server's tab, ssh is the program whatever the line says.
	p := s.plan("ssh me@devbox")
	expect(t, []any{p.Action, p.Path, len(p.Choices)}, []any{"run", "/usr/bin/ssh", 0})
	// On the app's machine, a line that only names a host opens a tab there; Option-Tab
	// reaches the program.
	s.OpensHosts = true
	p = s.plan("ssh -p 2222 me@devbox")
	expect(t, []any{p.Action, p.Name, p.Choices}, []any{"builtin", "ssh", []string{"builtin", "/usr/bin/ssh"}})
	p = s.asTyped("ssh me@devbox", s.cycle)
	expect(t, []any{p.Action, p.Path}, []any{"run", "/usr/bin/ssh"})
	s.Chosen = map[string]string{}
	// For one line the program can be asked for, and the name keeps what it means.
	p = s.asProgram("ssh me@devbox")
	expect(t, []any{p.Action, p.Path, p.args}, []any{"run", "/usr/bin/ssh", []string{"me@devbox"}})
	expect(t, []any{s.plan("ssh me@devbox").Action, len(s.Chosen)}, []any{"builtin", 0})
	expect(t, s.asProgram("export A=1").Action, "builtin")
	// Anything more is for the program.
	expect(t, s.plan("ssh me@devbox uptime").Action, "run")
	expect(t, s.plan("ssh -v me@devbox").Action, "run")
	expect(t, s.plan("ssh").Action, "run")
}
