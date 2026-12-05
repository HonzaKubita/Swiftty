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
}

func (s *Shell) home() string {
	if h := s.Env["HOME"]; h != "" {
		return h
	}
	h, _ := os.UserHomeDir()
	return h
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
	"browse": true}

// The built-in commands that only change what the shell knows: the startup file's lines.
var settings = map[string]bool{"export": true, "unset": true, "alias": true, "unalias": true}

// note is what the backend has to say about a line it handled itself.
type note struct {
	Kind  string `json:"kind"` // folder, set, removed, variables, error
	Text  string `json:"text"`
	Error bool   `json:"error"`
}

// goTo makes a folder the shell's own, when it is one that can be opened.
func (s *Shell) goTo(path string) note {
	info, err := os.Stat(path)
	if err != nil || !info.IsDir() {
		return note{Kind: "error", Text: "No folder at " + s.abbreviated(path), Error: true}
	}
	if syscall.Access(path, 1) != nil {
		return note{Kind: "error", Text: "No permission to open " + s.abbreviated(path), Error: true}
	}
	if path != s.Cwd {
		s.PrevCwd, s.Cwd = s.Cwd, path
	}
	return note{Kind: "folder", Text: s.abbreviated(path)}
}

// set carries out export, unset, alias or unalias.
func (s *Shell) set(p *Plan) note {
	failed := func(text string) note { return note{Kind: "error", Text: text, Error: true} }
	switch p.Name {
	case "export":
		var names []string
		for _, arg := range p.args {
			eq := strings.IndexByte(arg, '=')
			if eq < 0 {
				continue
			}
			if !isName(arg[:eq]) {
				return failed(arg[:eq] + " can't be a variable's name")
			}
			s.Env[arg[:eq]] = arg[eq+1:]
			names = append(names, arg[:eq])
		}
		if len(names) == 0 {
			return note{Kind: "set", Text: "Nothing to set"}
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
		var names []string
		for _, arg := range p.args {
			eq := strings.IndexByte(arg, '=')
			if eq <= 0 {
				if value, ok := s.Aliases[arg]; ok && len(p.args) == 1 {
					return note{Kind: "set", Text: arg + " means " + value}
				}
				return failed("An alias is written name='what it stands for'")
			}
			if strings.ContainsAny(arg[:eq], " \t/") {
				return failed(arg[:eq] + " can't be an alias's name")
			}
			s.Aliases[arg[:eq]] = arg[eq+1:]
			names = append(names, arg[:eq])
		}
		if len(names) == 0 {
			return note{Kind: "set", Text: strconv.Itoa(len(s.Aliases)) + " aliases"}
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
		declare read for while until if case select repeat [[ (( { time fg bg jobs wait disown pushd popd dirs history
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

type tokens struct {
	words  []word
	spans  []Span
	stop   string // set when only a real shell can read the line: why
	open   string // set when the line isn't finished: what is missing
	offset []int  // UTF-16 offset of every rune, plus the end
}

// tokenize splits a line into words, stopping at the first thing only a real shell understands.
func (s *Shell) tokenize(text string) tokens {
	chars := []rune(text)
	t := tokens{offset: make([]int, len(chars)+1)}
	total := 0
	for i, r := range chars {
		t.offset[i] = total
		if r > 0xFFFF {
			total += 2
		} else {
			total++
		}
	}
	t.offset[len(chars)] = total
	span := func(from, to int, kind string) Span {
		return Span{Loc: t.offset[from], Len: t.offset[to] - t.offset[from], Kind: kind}
	}

	var w *word
	i := 0
	begin := func() {
		if w == nil {
			w = &word{start: i}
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
	}
	// At a "$": the variable's value and how many runes it took; 0 for a plain "$".
	variable := func(at int) (string, int) {
		next := at + 1
		if next >= len(chars) {
			return "", 0
		}
		if chars[next] == '?' {
			return strconv.Itoa(s.LastExit), 2
		}
		if chars[next] == '{' {
			for e := next + 1; e < len(chars); e++ {
				if chars[e] == '}' {
					name := string(chars[next+1 : e])
					if !isName(name) {
						return "", 0
					}
					return s.Env[name], e - at + 1
				}
			}
			return "", 0
		}
		if !isNameStart(chars[next]) {
			return "", 0
		}
		e := next
		for e < len(chars) && isNameChar(chars[e]) {
			e++
		}
		return s.Env[string(chars[next:e])], e - at
	}
	stop := func(reason string, length int) tokens {
		to := i + length
		if to > len(chars) {
			to = len(chars)
		}
		t.spans = append(t.spans, span(i, to, "syntax"))
		t.stop = reason
		return t
	}
	next := func(r rune) bool { return i+1 < len(chars) && chars[i+1] == r }

	for i < len(chars) {
		c := chars[i]
		switch {
		case c == ' ' || c == '\t':
			end()
			i++
		case c == '\n':
			return stop("several lines", 1)
		case c == '\\':
			if i+1 >= len(chars) {
				t.open = "Nothing after the backslash"
				return t
			}
			literal(chars[i+1])
			i += 2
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
				t.open = "Missing closing '"
				return t
			}
			literals(string(chars[i+1 : closeAt]))
			t.spans = append(t.spans, span(i, closeAt+1, "string"))
			i = closeAt + 1
		case c == '"':
			begin()
			open := i
			j := i + 1
			closed := false
			var variables []Span
			for j < len(chars) {
				d := chars[j]
				if d == '"' {
					closed = true
					break
				}
				if d == '\\' && j+1 < len(chars) && strings.ContainsRune("\"\\$`", chars[j+1]) {
					literal(chars[j+1])
					j += 2
				} else if d == '`' || (d == '$' && j+1 < len(chars) && chars[j+1] == '(') {
					i = j
					return stop("command substitution", 1)
				} else if value, n := variable(j); d == '$' && n > 0 {
					literals(value)
					variables = append(variables, span(j, j+n, "variable"))
					j += n
				} else {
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
			if !closed {
				t.open = `Missing closing "`
				return t
			}
			i = j + 1
		case c == '$':
			if next('(') {
				return stop("command substitution", 2)
			}
			if value, n := variable(i); n > 0 {
				literals(value)
				t.spans = append(t.spans, span(i, i+n, "variable"))
				i += n
			} else {
				literal(c)
				i++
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
		case c == '*' || c == '?':
			begin()
			w.text += string(c)
			w.pattern += string(c)
			w.hasGlob = true
			i++
		case c == '~' && w == nil && (i+1 == len(chars) || strings.ContainsRune(" \t/", chars[i+1])):
			literals(s.home())
			i++
		case c == '~' && w != nil && w.assignName != "" && (len(w.text) == w.valueStart || strings.HasSuffix(w.text, ":")) &&
			(i+1 == len(chars) || strings.ContainsRune(" \t/:", chars[i+1])):
			// NAME=~/x and the folders of a path list, as shells read them.
			literals(s.home())
			i++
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

// plan works out how a line will run.
func (s *Shell) plan(text string) *Plan { return s.planExpanding(text, map[string]bool{}) }

func (s *Shell) planExpanding(text string, expanded map[string]bool) *Plan {
	t := s.tokenize(text)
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
	chars := []rune(text)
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
		case syscall.Access(full, 1) == nil:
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
	if builtins[name] {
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
		line := string(chars[:command.start]) + value + string(chars[command.end:])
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
	default:
		p.Action, p.Path = "run", meanings[choice]
	}
	if len(meanings) > 1 {
		out.Choices, out.Choice, out.cycles = meanings, choice, name
	}
	return out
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

// candidates lists every runnable file called name in the PATH's folders, in PATH order.
func (s *Shell) candidates(name, path string) []string {
	var out []string
	seen := map[string]bool{}
	for _, dir := range strings.Split(path, ":") {
		if dir == "" {
			dir = s.Cwd
		} else if !strings.HasPrefix(dir, "/") {
			dir = s.Cwd + "/" + dir
		}
		candidate := dir + "/" + name
		info, err := os.Stat(candidate)
		if err != nil || info.IsDir() || syscall.Access(candidate, 1) != nil {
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

// glob lists the files a pattern with * or ? matches, relative when the pattern is.
func (s *Shell) glob(pattern string) []string {
	relative := !strings.HasPrefix(pattern, "/")
	full := pattern
	strip := 0
	if relative {
		prefix := ""
		for _, r := range s.Cwd {
			if strings.ContainsRune(`*?[]\`, r) {
				prefix += `\`
			}
			prefix += string(r)
		}
		if !strings.HasSuffix(prefix, "/") {
			prefix += "/"
		}
		full = prefix + pattern
		strip = len(strings.TrimSuffix(s.Cwd, "/")) + 1
	}
	matches, err := filepath.Glob(full)
	if err != nil {
		return nil
	}
	// As in a shell, * doesn't match hidden files unless the pattern asks for them.
	wantsHidden := strings.HasPrefix(filepath.Base(pattern), ".")
	var out []string
	for _, m := range matches {
		if !wantsHidden && strings.HasPrefix(filepath.Base(m), ".") {
			continue
		}
		if relative {
			m = m[strip:]
		}
		out = append(out, m)
	}
	return out
}
