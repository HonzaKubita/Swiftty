package main

import (
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
)

// Shell is what a tab's shell knows: the folder, the variables, the aliases. The
// backend holds it itself; there is no shell process behind a tab.
type Shell struct {
	Cwd      string
	PrevCwd  string
	Env      map[string]string
	Aliases  map[string]string
	LastExit int
	// Chosen says what a name means when it can mean several things (Option-Tab): "alias",
	// "builtin", or a program's path.
	Chosen map[string]string
	// The tab is on the machine the app runs on, where "ssh host" can become a tab of the
	// app's on that host.
	OpensHosts bool
}

func (s *Shell) home() string {
	if h := s.Env["HOME"]; h != "" {
		return h
	}
	h, _ := os.UserHomeDir()
	return h
}

// mayRun is access(2)'s question whether a file may be run (or a folder entered).
const mayRun = 1

// plainFolder is a folder's path as the shell keeps its own: absolute, and without
// "..", "." or doubled slashes. False for a path that isn't absolute: there is nothing to
// read it against.
func plainFolder(path string) (string, bool) {
	if !filepath.IsAbs(path) {
		return "", false
	}
	return filepath.Clean(path), true
}

// absolute makes a path absolute against the shell's folder, with "~" as home.
func (s *Shell) absolute(p string) string {
	if p == "~" {
		p = s.home()
	} else if strings.HasPrefix(p, "~/") {
		p = s.home() + p[1:]
	}
	if !strings.HasPrefix(p, "/") {
		p = s.Cwd + "/" + p
	}
	return filepath.Clean(p)
}

// abbreviated shortens the home folder to "~".
func (s *Shell) abbreviated(p string) string {
	h := s.home()
	if h == "" || h == "/" {
		return p
	}
	if p == h {
		return "~"
	}
	if strings.HasPrefix(p, h+"/") {
		return "~" + p[len(h):]
	}
	return p
}

// Span is a stretch of the typed text (in UTF-16 units), for coloring it in the prompt.
type Span struct {
	Loc  int    `json:"loc"`
	Len  int    `json:"len"`
	Kind string `json:"kind"` // command, option, string, variable, assignment, syntax
}

// Plan says how a line will run, without running it.
type Plan struct {
	// empty, run, builtin, assign, shell, notFound, incomplete
	Action  string   `json:"action"`
	Path    string   `json:"path,omitempty"`
	Name    string   `json:"name,omitempty"`
	Message string   `json:"message,omitempty"`
	Argc    int      `json:"argc"`
	Alias   string   `json:"alias,omitempty"`
	Globbed int      `json:"globbed,omitempty"`
	Names   []string `json:"names,omitempty"`
	Spans   []Span   `json:"spans"`
	// Everything the command's name can mean ("alias", "builtin", or a program's path),
	// and which of them will run.
	Choices []string `json:"choices,omitempty"`
	Choice  int      `json:"choice"`

	args   []string
	env    map[string]string
	assign map[string]string
	cycles string // the name whose meaning Option-Tab changes
}

var builtins = map[string]bool{"cd": true, "export": true, "unset": true, "alias": true, "unalias": true, "exit": true, "clear": true,
	// The app's own text editor and its viewer (images, video, PDF, Markdown…).
	"edit": true, "view": true,
	// The app's file browser.
	"browse": true,
	// A tab on another machine (see sshDestination).
	"ssh": true}

// The built-in commands that only change what the shell knows: the startup file's lines.
var settings = map[string]bool{"export": true, "unset": true, "alias": true, "unalias": true}

// note is what the backend has to say about a line it handled itself.
type note struct {
	Kind  string `json:"kind"` // folder, set, removed, variables, error
	Text  string `json:"text"`
	Error bool   `json:"error"`
}

// goTo makes a folder the shell's own, when it is one that can be opened. Every move
// goes through here (or plainFolder), so Cwd is always an absolute path in its plain form.
func (s *Shell) goTo(to string) note {
	path, absolute := plainFolder(to)
	if !absolute {
		return note{Kind: "error", Text: "No folder at " + to, Error: true}
	}
	info, err := os.Stat(path)
	if err != nil || !info.IsDir() {
		return note{Kind: "error", Text: "No folder at " + s.abbreviated(path), Error: true}
	}
	if syscall.Access(path, mayRun) != nil {
		return note{Kind: "error", Text: "No permission to open " + s.abbreviated(path), Error: true}
	}
	if path != s.Cwd {
		s.PrevCwd, s.Cwd = s.Cwd, path
	}
	return note{Kind: "folder", Text: s.abbreviated(path)}
}

// set carries out export, unset, alias or unalias. A line that can't be carried out
// whole changes nothing: every argument is looked at before the first is applied.
func (s *Shell) set(p *Plan) note {
	failed := func(text string) note { return note{Kind: "error", Text: text, Error: true} }
	switch p.Name {
	case "export":
		// "export NAME" alone has nothing to do: every variable is passed on to programs.
		var names []string
		for _, arg := range p.args {
			if eq := strings.IndexByte(arg, '='); eq >= 0 {
				if !isName(arg[:eq]) {
					return failed(arg[:eq] + " can't be a variable's name")
				}
				names = append(names, arg[:eq])
			}
		}
		if len(names) == 0 {
			return note{Kind: "set", Text: "Nothing to set"}
		}
		for _, arg := range p.args {
			if eq := strings.IndexByte(arg, '='); eq >= 0 {
				s.Env[arg[:eq]] = arg[eq+1:]
			}
		}
		return note{Kind: "set", Text: "Set " + strings.Join(names, ", ")}
	case "unset":
		var known []string
		for _, name := range p.args {
			if _, ok := s.Env[name]; ok {
				delete(s.Env, name)
				known = append(known, name)
			}
		}
		if len(known) == 0 {
			return note{Kind: "removed", Text: "Nothing to remove"}
		}
		return note{Kind: "removed", Text: "Removed " + strings.Join(known, ", ")}
	case "alias":
		if len(p.args) == 0 {
			return note{Kind: "set", Text: strconv.Itoa(len(s.Aliases)) + " aliases"}
		}
		// A name by itself asks what it stands for.
		if value, ok := s.Aliases[p.args[0]]; ok && len(p.args) == 1 {
			return note{Kind: "set", Text: p.args[0] + " means " + value}
		}
		var names []string
		for _, arg := range p.args {
			eq := strings.IndexByte(arg, '=')
			if eq <= 0 {
				return failed("An alias is written name='what it stands for'")
			}
			if strings.ContainsAny(arg[:eq], " \t/") {
				return failed(arg[:eq] + " can't be an alias's name")
			}
			names = append(names, arg[:eq])
		}
		for _, arg := range p.args {
			eq := strings.IndexByte(arg, '=')
			s.Aliases[arg[:eq]] = arg[eq+1:]
		}
		return note{Kind: "set", Text: "Alias " + strings.Join(names, ", ")}
	case "unalias":
		var known []string
		for _, name := range p.args {
			if _, ok := s.Aliases[name]; ok {
				delete(s.Aliases, name)
				known = append(known, name)
			}
		}
		if len(known) == 0 {
			return note{Kind: "removed", Text: "Nothing to remove"}
		}
		return note{Kind: "removed", Text: "Removed " + strings.Join(known, ", ")}
	}
	return failed("Not something that can be set")
}

// Words that only mean something inside a real shell.
var shellWords = map[string]bool{}

func init() {
	for _, w := range strings.Fields(`. source eval exec setopt unsetopt function autoload typeset local
		declare read for while until if case select repeat [[ (( { ! time fg bg jobs wait disown pushd popd dirs history
		fc type whence where set builtin command noglob print trap ulimit umask bindkey compdef rehash hash let return
		shift zmodload zstyle shopt`) {
		shellWords[w] = true
	}
}

type word struct {
	text       string
	pattern    string
	hasGlob    bool
	start, end int // rune indexes in the typed text
	assignName string
	valueStart int // byte index in text where the value starts
}

func isNameStart(r rune) bool {
	return r == '_' || (r < 128 && (r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z'))
}
func isNameChar(r rune) bool { return isNameStart(r) || (r >= '0' && r <= '9') }
func isName(s string) bool {
	if s == "" {
		return false
	}
	for i, r := range s {
		if i == 0 && !isNameStart(r) || !isNameChar(r) {
			return false
		}
	}
	return true
}

// source is a text being read: its runes, and where each is in UTF-16 (plus the end),
// which is how the app counts when it colors the text.
type source struct {
	chars  []rune
	offset []int
}

func read(text string) source {
	src := source{chars: []rune(text)}
	src.offset = make([]int, len(src.chars)+1)
	total := 0
	for i, r := range src.chars {
		src.offset[i] = total
		if r > 0xFFFF {
			total += 2
		} else {
			total++
		}
	}
	src.offset[len(src.chars)] = total
	return src
}

type tokens struct {
	words  []word
	spans  []Span
	stop   string // set when only a real shell can read the line: why
	open   string // set when the line isn't finished: what is missing
	runsOn bool   // what is missing is a closing quote: everything after it was taken for quoted
	offset []int  // the source's UTF-16 offsets
	// The statement that was read: where it starts in the source, where its own text
	// ends, and where the next one starts (past the line break or the comment).
	from, end, next int
}

// dollar is what a "$" stands for where it is written.
type dollar struct {
	value  string // a variable's value
	length int    // how many runes it takes; 0 for a "$" that is only itself
	shell  string // set when it is something only a real shell works out: what
	open   string // set when it isn't finished: what is missing
}

// dollarAt reads the "$" at a place in the text. Swiftty's own language knows $NAME,
// ${NAME} and $?; everything else a shell would expand there is left to a shell.
func (s *Shell) dollarAt(chars []rune, at int, quoted bool) dollar {
	if at+1 >= len(chars) {
		return dollar{}
	}
	switch c := chars[at+1]; {
	case c == '?':
		return dollar{value: strconv.Itoa(s.LastExit), length: 2}
	case c == '_' && (at+2 >= len(chars) || !isNameChar(chars[at+2])):
		// $_ alone is the shell's own (the last argument of the last command), not a variable.
		return dollar{shell: "a shell parameter", length: 2}
	case isNameStart(c):
		e := at + 1
		for e < len(chars) && isNameChar(chars[e]) {
			e++
		}
		return dollar{value: s.Env[string(chars[at+1:e])], length: e - at}
	case c == '{':
		for e := at + 2; e < len(chars) && chars[e] != '\n'; e++ {
			if chars[e] == '}' {
				if name := string(chars[at+2 : e]); isName(name) {
					return dollar{value: s.Env[name], length: e - at + 1}
				}
				// ${NAME:-else}, ${#NAME}, ${NAME//a/b}…
				return dollar{shell: "a parameter expansion", length: e - at + 1}
			}
		}
		return dollar{open: "Missing closing }"}
	case c == '(' && at+2 < len(chars) && chars[at+2] == '(':
		return dollar{shell: "arithmetic", length: 3}
	case c == '(':
		return dollar{shell: "command substitution", length: 2}
	case c == '[':
		return dollar{shell: "arithmetic", length: 2}
	case strings.ContainsRune("$!#@*-", c) || (c >= '0' && c <= '9'):
		// The shell's own: its process, its arguments, its last background job.
		return dollar{shell: "a shell parameter", length: 2}
	case c == '\'' && !quoted:
		return dollar{shell: "a $'…' string", length: 2}
	}
	return dollar{}
}

// quoteEnd is where the quote that opens at a place closes, or -1.
func quoteEnd(chars []rune, at int) int {
	for j := at + 1; j < len(chars); j++ {
		if chars[j] == '\\' && chars[at] == '"' {
			j++
		} else if chars[j] == chars[at] {
			return j
		}
	}
	return -1
}

// statementEnd is where the statement that a place is in ends: at the next line break
// that is neither inside quotes nor escaped, or at the text's end. A comment is passed
// over as it is: an apostrophe in one opens nothing.
func statementEnd(chars []rune, at int) int {
	for start := at; at < len(chars) && chars[at] != '\n'; at++ {
		switch c := chars[at]; {
		case c == '\\' && at+2 < len(chars) && chars[at+1] == '\r' && chars[at+2] == '\n':
			at += 2
		case c == '\\':
			at++
		case c == '\'' || c == '"':
			if at = quoteEnd(chars, at); at < 0 {
				return len(chars)
			}
		case c == '#' && at > start && (chars[at-1] == ' ' || chars[at-1] == '\t'):
			for at < len(chars) && chars[at] != '\n' {
				at++
			}
			return at
		}
	}
	return min(at, len(chars))
}

// Where a word ends for certain, whatever it is made of.
func endsWord(r rune) bool { return strings.ContainsRune(" \t\n;|&<>()`", r) }

// braceExpansion says how many runes the brace expansion that starts at a "{" takes
// ({a,b}, {1..5}). 0 when the braces are only themselves: the {} of find -exec, {x},
// a brace that the word ends before closing.
func braceExpansion(chars []rune, at int) int {
	depth, several := 0, false
	for j := at; j < len(chars); j++ {
		switch c := chars[j]; {
		case c == '\\':
			j++
		case c == '\'' || c == '"':
			if j = quoteEnd(chars, j); j < 0 {
				return 0
			}
		case endsWord(c):
			return 0
		case c == '{':
			depth++
		case c == ',' && depth == 1, c == '.' && depth == 1 && j+1 < len(chars) && chars[j+1] == '.':
			several = true
		case c == '}':
			if depth--; depth == 0 {
				if several {
					return j - at + 1
				}
				return 0
			}
		}
	}
	return 0
}

// characterClass says how many runes the [abc] of a file name pattern that starts at a
// "[" takes. 0 when the bracket is only itself: the [ that is test's other name, [],
// one the word ends before closing.
func characterClass(chars []rune, at int) int {
	j := at + 1
	if j < len(chars) && (chars[j] == '!' || chars[j] == '^') {
		j++
	}
	if j < len(chars) && chars[j] == ']' {
		j++ // right after the opening bracket, "]" is one of the class
	}
	for ; j < len(chars); j++ {
		switch c := chars[j]; {
		case c == '\\':
			j++
		case c == '\'' || c == '"':
			if j = quoteEnd(chars, j); j < 0 {
				return 0
			}
		case endsWord(c):
			return 0
		case c == ']':
			return j - at + 1
		}
	}
	return 0
}

// tokenize splits a line into words, stopping at the first thing only a real shell understands.
func (s *Shell) tokenize(text string) tokens { return s.scan(read(text), 0, false) }

// scan reads one statement, from a place in the text on. What Swiftty's own language
// defines becomes words: plain and quoted text, $NAME, ${NAME} and $?, "~" for the home
// folder, * and ? for file names, NAME=value. Anything else a shell would read as
// syntax stops the scan (see stop): the whole line is then a real shell's to run.
//
// A line typed at the prompt is one statement. In a script (the startup file) a
// statement ends at a line break outside quotes, and a "#" where a word would start
// begins a comment that runs to the end of its line.
func (s *Shell) scan(src source, from int, script bool) tokens {
	chars := src.chars
	t := tokens{offset: src.offset, from: from, end: len(chars), next: len(chars)}
	span := func(from, to int, kind string) Span {
		return Span{Loc: t.offset[from], Len: t.offset[to] - t.offset[from], Kind: kind}
	}

	var w *word
	i := from
	// Where a variable with nothing in it stood in front of the word to come: it adds no
	// text and starts no word, but what was typed for the word begins there.
	blank := -1
	begin := func() {
		if w == nil {
			w = &word{start: i}
			if blank >= 0 {
				w.start, blank = blank, -1
			}
		}
	}
	literal := func(r rune) {
		begin()
		w.text += string(r)
		if strings.ContainsRune(`*?[]\`, r) {
			w.pattern += `\`
		}
		w.pattern += string(r)
	}
	literals := func(str string) {
		begin()
		for _, r := range str {
			literal(r)
		}
	}
	end := func() {
		if w != nil {
			w.end = i
			t.words = append(t.words, *w)
			w = nil
		}
		blank = -1
	}
	// The line that holds a place ends the statement; the next one starts after it.
	restOfLine := func(at int) {
		for t.end = at; t.end < len(chars) && chars[t.end] != '\n'; t.end++ {
		}
		t.next = min(t.end+1, len(chars))
	}
	// Where the double quotes that are being read opened, or -1.
	quoted := -1
	// stop hands the line to a real shell: what is at i is syntax Swiftty's language
	// doesn't define. A script goes on with its next statement, which starts where this
	// one ends for a shell: past the quotes it holds, also those that span lines.
	stop := func(reason string, length int) tokens {
		t.spans = append(t.spans, span(i, min(i+length, len(chars)), "syntax"))
		t.stop = reason
		if script {
			from := i
			if quoted >= 0 {
				from = quoted
			}
			t.end = statementEnd(chars, from)
			t.next = min(t.end+1, len(chars))
		}
		return t
	}
	// unfinished says the line lacks something. A quote that isn't closed has taken
	// everything after it. Anything else that isn't closed ends with its line: a script
	// goes on with the next.
	unfinished := func(missing string, quote bool) tokens {
		t.open, t.runsOn = missing, quote
		if script && !quote {
			restOfLine(i)
		}
		return t
	}
	next := func(r rune) bool { return i+1 < len(chars) && chars[i+1] == r }
	// After a "~": does the home folder's name end here (and a path, if any, go on)?
	homeEnds := func(at int, also string) bool {
		return at >= len(chars) || strings.ContainsRune(" \t\n/"+also, chars[at])
	}
	// After a "~": how far the name of a user or of one of the shell's folders goes (~root, ~+).
	named := func(at int) int {
		e := at
		for e < len(chars) && (isNameChar(chars[e]) || strings.ContainsRune(".+-", chars[e])) {
			e++
		}
		return e - at
	}

	for i < len(chars) {
		c := chars[i]
		// "~" means a folder at the start of a word, and in NAME=~/x or a path list's parts.
		tildeAt := c == '~' && w == nil && blank < 0
		tildeIn := c == '~' && w != nil && w.assignName != "" && (len(w.text) == w.valueStart || strings.HasSuffix(w.text, ":"))
		switch {
		case c == ' ' || c == '\t' || (script && c == '\r' && next('\n')):
			end()
			i++
		case c == '\n' && script:
			end()
			t.end, t.next = i, i+1
			return t
		case c == '\n':
			return stop("several lines", 1)
		case c == '#' && w == nil && blank < 0 && script:
			restOfLine(i)
			t.end = i
			return t
		case c == '#' && w == nil && blank < 0 && len(t.words) == 0 && !strings.ContainsRune(string(chars[i:]), '\n'):
			// Nothing but a comment: nothing to run, and no shell is needed to do that.
			t.end = i
			return t
		case c == '#' && w == nil && blank < 0:
			return stop("a comment", len(chars)-i)
		case c == '\\':
			if i+1 >= len(chars) {
				return unfinished("Nothing after the backslash", false)
			}
			// A backslash at the end of a line joins it to the next.
			if chars[i+1] == '\r' && i+2 < len(chars) && chars[i+2] == '\n' {
				i += 3
			} else if chars[i+1] == '\n' {
				i += 2
			} else {
				literal(chars[i+1])
				i += 2
			}
		case c == '\'':
			closeAt := -1
			for j := i + 1; j < len(chars); j++ {
				if chars[j] == '\'' {
					closeAt = j
					break
				}
			}
			if closeAt < 0 {
				t.spans = append(t.spans, span(i, len(chars), "string"))
				return unfinished("Missing closing '", true)
			}
			literals(string(chars[i+1 : closeAt]))
			t.spans = append(t.spans, span(i, closeAt+1, "string"))
			i = closeAt + 1
		case c == '"':
			begin()
			open := i
			quoted = open
			j := i + 1
			closed := false
			missing := "" // what an expansion inside the quotes lacks
			var variables []Span
			for j < len(chars) && missing == "" {
				d := chars[j]
				if d == '"' {
					closed = true
					break
				}
				if d == '\\' && j+1 < len(chars) && strings.ContainsRune("\"\\$`", chars[j+1]) {
					literal(chars[j+1])
					j += 2
					continue
				}
				if d == '`' {
					i = j
					return stop("command substitution", 1)
				}
				v := dollar{}
				if d == '$' {
					v = s.dollarAt(chars, j, true)
				}
				switch {
				case v.shell != "":
					i = j
					return stop(v.shell, v.length)
				case v.open != "":
					missing = v.open
				case v.length > 0:
					literals(v.value)
					variables = append(variables, span(j, j+v.length, "variable"))
					j += v.length
				default:
					literal(d)
					j++
				}
			}
			if closed {
				t.spans = append(t.spans, span(open, j+1, "string"))
			} else {
				t.spans = append(t.spans, span(open, len(chars), "string"))
			}
			t.spans = append(t.spans, variables...)
			if missing != "" {
				i = j
				return unfinished(missing, false)
			}
			if !closed {
				return unfinished(`Missing closing "`, true)
			}
			quoted = -1
			i = j + 1
		case c == '$':
			v := s.dollarAt(chars, i, false)
			switch {
			case v.shell != "":
				return stop(v.shell, v.length)
			case v.open != "":
				return unfinished(v.open, false)
			case v.length == 0:
				literal(c)
				i++
			default:
				// A variable with nothing in it adds nothing: no empty argument comes of
				// $UNSET (of "$UNSET" one does: the quotes start a word).
				if v.value != "" {
					literals(v.value)
				} else if w == nil && blank < 0 {
					blank = i
				}
				t.spans = append(t.spans, span(i, i+v.length, "variable"))
				i += v.length
			}
		case c == '`':
			return stop("command substitution", 1)
		case c == '|':
			if next('|') {
				return stop("a pipe", 2)
			}
			return stop("a pipe", 1)
		case c == '&':
			if next('&') {
				return stop("several commands", 2)
			}
			return stop("a background job", 1)
		case c == ';':
			return stop("several commands", 1)
		case c == '<' || c == '>':
			return stop("redirection", 1)
		case c == '(' || c == ')':
			return stop("a subshell", 1)
		case c == '{' && braceExpansion(chars, i) > 0:
			return stop("a brace expansion", braceExpansion(chars, i))
		case c == '[' && characterClass(chars, i) > 0:
			return stop("a character class", characterClass(chars, i))
		case c == '*' && next('*'):
			// zsh looks through folders inside folders for this; the others don't. Whichever
			// shell it is knows what it means by it.
			return stop("a recursive pattern", 2)
		case c == '*' || c == '?':
			begin()
			w.text += string(c)
			w.pattern += string(c)
			w.hasGlob = true
			i++
		case tildeAt && homeEnds(i+1, ""), tildeIn && homeEnds(i+1, ":"):
			literals(s.home())
			i++
		case tildeAt && homeEnds(i+1+named(i+1), ""), tildeIn && homeEnds(i+1+named(i+1), ":"):
			// ~name: someone else's home folder, or one the shell keeps (~+, ~-).
			return stop("a ~name folder", 1+named(i+1))
		case c == '=' && w != nil && w.assignName == "" && isName(w.text) && string(chars[w.start:i]) == w.text:
			// NAME= typed plainly (no quotes or variables in the name).
			w.assignName = w.text
			literal(c)
			w.valueStart = len(w.text)
			i++
		default:
			literal(c)
			i++
		}
	}
	end()
	return t
}

// asTyped plans a line the way it will be read when it is run: without the blanks and
// line breaks around it. The colors still count from where the typed text starts.
func (s *Shell) asTyped(text string, plan func(string) *Plan) *Plan {
	line := strings.TrimSpace(text)
	p := plan(line)
	lead := 0
	for _, r := range text[:strings.Index(text, line)] {
		if lead++; r > 0xFFFF {
			lead++
		}
	}
	for i := range p.Spans {
		p.Spans[i].Loc += lead
	}
	return p
}

// plan works out how a line will run.
func (s *Shell) plan(text string) *Plan { return s.planExpanding(text, map[string]bool{}) }

func (s *Shell) planExpanding(text string, expanded map[string]bool) *Plan {
	src := read(text)
	return s.planTokens(src, s.scan(src, 0, false), expanded)
}

// planTokens works out how a statement that was read will run.
func (s *Shell) planTokens(src source, t tokens, expanded map[string]bool) *Plan {
	p := &Plan{Spans: t.spans}
	if p.Spans == nil {
		p.Spans = []Span{}
	}
	if t.stop != "" {
		p.Action, p.Message = "shell", t.stop
		return p
	}
	if t.open != "" {
		p.Action, p.Message = "incomplete", t.open
		return p
	}
	if len(t.words) == 0 {
		p.Action = "empty"
		return p
	}
	chars := src.chars
	wordSpan := func(w word, kind string) Span {
		return Span{Loc: t.offset[w.start], Len: t.offset[w.end] - t.offset[w.start], Kind: kind}
	}
	// Whole-word colors go first, so quotes and variables inside them stay on top.
	var front []Span

	// NAME=value words in front set variables (for this command, or for good when alone).
	assign := map[string]string{}
	rest := t.words
	for len(rest) > 0 && rest[0].assignName != "" {
		assign[rest[0].assignName] = rest[0].text[rest[0].valueStart:]
		p.Names = append(p.Names, rest[0].assignName)
		front = append(front, wordSpan(rest[0], "assignment"))
		rest = rest[1:]
	}
	if len(rest) == 0 {
		p.Spans = append(front, p.Spans...)
		p.Action, p.assign = "assign", assign
		sort.Strings(p.Names)
		return p
	}
	p.Names = nil
	command := rest[0]
	front = append(front, wordSpan(command, "command"))
	for _, w := range rest[1:] {
		if strings.HasPrefix(w.text, "-") {
			front = append(front, wordSpan(w, "option"))
		}
	}
	p.Spans = append(front, p.Spans...)

	name := command.text
	p.Name = name

	// File names for * and ?.
	for _, w := range rest[1:] {
		if w.hasGlob {
			if matches := s.glob(w.pattern); len(matches) > 0 {
				p.args = append(p.args, matches...)
				p.Globbed += len(matches)
				continue
			}
		}
		p.args = append(p.args, w.text)
	}
	p.Argc = len(p.args)

	env := map[string]string{}
	for k, v := range s.Env {
		env[k] = v
	}
	for k, v := range assign {
		env[k] = v
	}
	p.env = env
	if strings.Contains(name, "/") {
		full := s.absolute(name)
		info, err := os.Stat(full)
		switch {
		case err != nil:
			p.Action, p.Message = "notFound", "No such file"
		case info.IsDir() && len(p.args) == 0:
			// A folder by itself: go there.
			p.Action, p.Name, p.args = "builtin", "cd", []string{name}
		case info.IsDir():
			p.Action, p.Message = "notFound", "That is a folder"
		case syscall.Access(full, mayRun) == nil:
			p.Action, p.Path = "run", full
		default:
			p.Action, p.Message = "notFound", "Not a program (no permission to run it)"
		}
		return p
	}

	// Everything the name can mean, in the order it is tried: an alias, Swiftty's own
	// command, then the programs called that in the PATH's folders. The first runs,
	// unless another was picked for the tab (Option-Tab moves on to the next).
	var meanings []string
	if _, ok := s.Aliases[name]; ok && !expanded[name] && len(expanded) < 8 {
		meanings = append(meanings, meansAlias)
	}
	if len(meanings) == 0 && shellWords[name] {
		p.Action, p.Message = "shell", "a shell command"
		return p
	}
	if builtins[name] && (name != "ssh" || s.opensHost(p.args)) {
		meanings = append(meanings, meansBuiltin)
	}
	meanings = append(meanings, s.candidates(name, env["PATH"])...)
	if len(meanings) == 0 {
		p.Action, p.Message = "notFound", "No program called "+name
		return p
	}
	choice := 0
	for i, m := range meanings {
		if m == s.Chosen[name] {
			choice = i
		}
	}
	out := p
	switch meanings[choice] {
	case meansAlias:
		// An alias stands for the start of another line: plan that one.
		value := s.Aliases[name]
		line := string(chars[t.from:command.start]) + value + string(chars[command.end:t.end])
		expanded[name] = true
		out = s.planExpanding(line, expanded)
		out.Spans = p.Spans
		if out.Alias == "" {
			out.Alias = value
		}
		if out.Action == "shell" {
			out.Message = "an alias that needs it"
		}
	case meansBuiltin:
		p.Action = "builtin"
		if name == "exit" {
			if remove, problem := s.leaving(p.args); remove && problem == "" {
				p.Message = "Close the tab and remove Swiftty's backend from this machine"
			}
		}
	default:
		p.Action, p.Path = "run", meanings[choice]
	}
	if len(meanings) > 1 {
		out.Choices, out.Choice, out.cycles = meanings, choice, name
	}
	return out
}

// removeBackend is what "exit" can be told on another machine: Swiftty's backend, which
// the app put there, goes from it as the tab closes.
const removeBackend = "--remove-backend"

// leaving reads the arguments of "exit": whether the backend is to be removed from the
// machine as well, or what stands in the way. (Removing it is the app's to do, as putting
// it there was. On the app's own machine the backend is part of the app.) Anything that
// isn't an option is let be, as the exit code a shell would take there.
func (s *Shell) leaving(args []string) (remove bool, problem string) {
	for _, a := range args {
		switch {
		case a == removeBackend:
			remove = true
		case strings.HasPrefix(a, "-"):
			return false, "exit doesn't know " + a + ": exit " + removeBackend
		}
	}
	if remove && s.OpensHosts {
		return false, "Swiftty's backend is part of the app on this Mac: " + removeBackend + " is for a tab on another machine"
	}
	return remove, ""
}

// opensHost says whether "ssh" with these arguments is the app's own command: a tab of
// the app's on that machine. It is when the tab is on the app's machine and the line only
// names where to connect. Anything more (ssh's options, a command to run there) is for
// the ssh program.
func (s *Shell) opensHost(args []string) bool {
	_, plain := sshDestination(args)
	return s.OpensHosts && plain
}

// sshDestination reads the arguments of an "ssh" that only says where to connect: one
// destination, with or without "-p PORT". It answers the destination as the app's hosts
// take it: "host", "user@host" or "user@host:port" (or an ssh:// address as it was typed).
func sshDestination(args []string) (string, bool) {
	destination, port := "", ""
	for i := 0; i < len(args); i++ {
		switch a := args[i]; {
		case a == "-p" && port == "" && i+1 < len(args):
			i++
			port = args[i]
		case a == "" || strings.HasPrefix(a, "-") || destination != "":
			return "", false
		default:
			destination = a
		}
	}
	if destination == "" {
		return "", false
	}
	if port == "" {
		return destination, true
	}
	if n, err := strconv.Atoi(port); err != nil || n < 1 || n > 65535 || strings.HasPrefix(destination, "ssh://") {
		return "", false
	}
	// An IPv6 address carries a port in brackets.
	if at := strings.LastIndex(destination, "@"); strings.Contains(destination[at+1:], ":") {
		return destination[:at+1] + "[" + destination[at+1:] + "]:" + port, true
	}
	return destination + ":" + port, true
}

// What a name can mean besides a program (whose meaning is its path).
const (
	meansAlias   = "alias"
	meansBuiltin = "builtin"
)

// cycle makes the next thing the line's command name can mean the one that runs.
func (s *Shell) cycle(text string) *Plan {
	p := s.plan(text)
	if len(p.Choices) > 1 && p.cycles != "" {
		s.Chosen[p.cycles] = p.Choices[(p.Choice+1)%len(p.Choices)]
		p = s.plan(text)
	}
	return p
}

// asProgram plans the line with its command meaning the program of that name, for this
// once, where the name means the app's own command first ("ssh host"). What the name
// means for the tab stays as it was.
func (s *Shell) asProgram(text string) *Plan {
	p := s.plan(text)
	if p.Action != "builtin" || p.cycles == "" {
		return p
	}
	for _, meaning := range p.Choices {
		if meaning == meansAlias || meaning == meansBuiltin {
			continue
		}
		before, chosen := s.Chosen[p.cycles]
		s.Chosen[p.cycles] = meaning
		p = s.plan(text)
		if chosen {
			s.Chosen[p.cycles] = before
		} else {
			delete(s.Chosen, p.cycles)
		}
		break
	}
	return p
}

// pathFolder is the folder one entry of a PATH names: an empty entry is the shell's own
// folder, and one that isn't absolute is read against it.
func (s *Shell) pathFolder(dir string) string {
	if filepath.IsAbs(dir) {
		return dir
	}
	return filepath.Join(s.Cwd, dir)
}

// candidates lists every runnable file called name in the PATH's folders, in PATH order.
func (s *Shell) candidates(name, path string) []string {
	var out []string
	seen := map[string]bool{}
	for _, dir := range strings.Split(path, ":") {
		candidate := filepath.Join(s.pathFolder(dir), name)
		info, err := os.Stat(candidate)
		if err != nil || info.IsDir() || syscall.Access(candidate, mayRun) != nil {
			continue
		}
		// The same file reached through two folders (a symlinked /bin) counts once.
		realPath, err := filepath.EvalSymlinks(candidate)
		if err != nil {
			realPath = candidate
		}
		if !seen[realPath] {
			seen[realPath] = true
			out = append(out, candidate)
		}
	}
	return out
}

// glob lists the files a pattern with * or ? matches. Each is written the way the
// pattern was typed: relative when it is, with the same "./" or "../" in front (so that
// "./-*" can't turn a file's name into an option). The pattern's folders are walked one
// part at a time, which is also where hidden files are left out: a name that starts with
// "." only matches a part that starts with one, wherever in the path it is.
func (s *Shell) glob(pattern string) []string {
	// What was found so far, as it will be written, and where that really is.
	found := []string{""}
	if strings.HasPrefix(pattern, "/") {
		found = []string{"/"}
	}
	join := func(written, name string) string {
		if written == "" || strings.HasSuffix(written, "/") {
			return written + name
		}
		return written + "/" + name
	}
	where := func(written string) string {
		if strings.HasPrefix(written, "/") {
			return written
		}
		return join(s.Cwd, written)
	}
	wild := false // whether the last part read had * or ? in it
	for _, part := range strings.Split(pattern, "/") {
		if part == "" {
			continue // the slash in front, at the end, or a doubled one
		}
		wild = hasWildcard(part)
		var next []string
		for _, written := range found {
			if !wild {
				next = append(next, join(written, unescaped(part)))
				continue
			}
			// A folder that can't be listed (or isn't one) has nothing that matches.
			entries, err := os.ReadDir(where(written))
			if err != nil {
				continue
			}
			for _, entry := range entries { // in name order
				name := entry.Name()
				if strings.HasPrefix(name, ".") && !strings.HasPrefix(part, ".") {
					continue
				}
				// (A part is made of *, ? and escaped characters only, which is nothing Match
				// can object to.)
				if matched, err := filepath.Match(part, name); err == nil && matched {
					next = append(next, join(written, name))
				}
			}
		}
		found = next
	}
	// Names that were only spelled out (the config of */config) have yet to be looked for;
	// a pattern that ends in a slash asks for folders.
	folders := strings.HasSuffix(pattern, "/")
	var out []string
	for _, written := range found {
		if folders {
			if info, err := os.Stat(where(written)); err == nil && info.IsDir() {
				out = append(out, written+"/")
			}
		} else if wild {
			out = append(out, written)
		} else if _, err := os.Lstat(where(written)); err == nil {
			out = append(out, written)
		}
	}
	return out
}

// hasWildcard says whether a part of a pattern has a * or ? that isn't escaped.
func hasWildcard(part string) bool {
	for i := 0; i < len(part); i++ {
		if part[i] == '\\' {
			i++
		} else if part[i] == '*' || part[i] == '?' {
			return true
		}
	}
	return false
}

// unescaped is a part of a pattern as the name it spells, without the pattern's backslashes.
func unescaped(part string) string {
	var out strings.Builder
	for i := 0; i < len(part); i++ {
		if part[i] == '\\' && i+1 < len(part) {
			i++
		}
		out.WriteByte(part[i])
	}
	return out.String()
}
