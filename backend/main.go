// swiftty-backend is the half of Swiftty that runs where the commands run: on this
// Mac, or on a server reached over ssh. It holds a tab's shell state, reads command
// lines, starts programs on pseudo-terminals and lists files for completion. The app
// talks to it over its standard input and output:
//
//	frame = kind (1 byte) + tab (4 bytes) + length (4 bytes, both big endian) + payload
//	'J'   a JSON message (requests carry "id", replies "re", events "ev")
//	'O'   what the running program printed        (backend → app)
//	'I'   what the user typed for it              (app → backend)
//	'B'   a stretch of a file's bytes, after the id of the request that asked (backend → app)
//
// One backend serves every tab the app has on its machine, so a server is reached over
// one connection however many tabs are open on it. Each tab has a number the app picks:
// "init" under a new number opens a tab, "close" ends it. Tabs share nothing but the
// stream. When the backend's input closes, it ends what runs in every tab and exits.
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unicode/utf8"
)

// Version names the protocol; the app installs the backend on servers under this name.
const Version = "3"

// Magic starts the stream, so anything a server's login files print first can be skipped.
const Magic = "\x00SWIFTTY-BACKEND " + Version + "\n"

type request struct {
	Op     string   `json:"op"`
	ID     int      `json:"id"`
	Text   string   `json:"text"`
	Shell  bool     `json:"shell"`
	Argv   []string `json:"argv"`
	Cols   uint16   `json:"cols"`
	Rows   uint16   `json:"rows"`
	XPx    uint16   `json:"xpx"`
	YPx    uint16   `json:"ypx"`
	Dir    string   `json:"dir"`
	Prefix string   `json:"prefix"`
	Limit  int      `json:"limit"`
	Dirs   []string `json:"dirs"`
	Script string   `json:"script"`
	Name   string   `json:"name"`
	Value  *string  `json:"value"`
	Cwd    string   `json:"cwd"`
	Lang   string   `json:"lang"`
	Signal string   `json:"signal"`
	Path   string   `json:"path"`
	Offset int64    `json:"offset"`
}

type entry struct {
	Name string `json:"n"`
	Dir  bool   `json:"d"`
	Exec bool   `json:"x"`
}

type message struct {
	Re       *int              `json:"re,omitempty"`
	Ev       string            `json:"ev,omitempty"`
	Plan     *Plan             `json:"plan,omitempty"`
	Result   string            `json:"result,omitempty"`
	Note     *note             `json:"note,omitempty"`
	ViaShell bool              `json:"viaShell,omitempty"`
	Entries  *[]entry          `json:"entries,omitempty"`
	Names    *[]string         `json:"names,omitempty"`
	Out      *string           `json:"out,omitempty"`
	Cwd      string            `json:"cwd,omitempty"`
	Home     string            `json:"home,omitempty"`
	Shell    string            `json:"shell,omitempty"`
	Env      map[string]string `json:"env,omitempty"`
	LastExit *int              `json:"lastExit,omitempty"`
	Code     *int              `json:"code,omitempty"`
	Path     string            `json:"path,omitempty"`
	Size     *int64            `json:"size,omitempty"`
}

type running struct {
	cmd      *exec.Cmd
	master   *os.File
	keys     *keys
	viaShell bool
	stateDir string
}

// signal stops the running program from outside, whatever it does with its keys:
// "INT" (as ⌃C would), "TERM" (asks it to end) or "KILL" (ends it, no questions).
// It goes to the whole session the program leads, and to whatever group holds the
// terminal (a shell may have put the program in a group of its own).
func (r *running) signal(name string) {
	sig, ok := map[string]syscall.Signal{"INT": syscall.SIGINT, "TERM": syscall.SIGTERM, "KILL": syscall.SIGKILL, "HUP": syscall.SIGHUP}[name]
	if !ok || r.cmd.Process == nil {
		return
	}
	leader := r.cmd.Process.Pid
	syscall.Kill(-leader, sig)
	if group := foregroundGroup(r.master); group > 0 && group != leader {
		syscall.Kill(-group, sig)
	}
	if sig == syscall.SIGKILL {
		// Not only the group: anything that moved to a group of its own still dies.
		syscall.Kill(leader, sig)
	}
}

// keys holds what was typed for a program until the program takes it. One that doesn't
// read must not hold up the other tabs: their typing comes down the same stream.
type keys struct {
	mu      sync.Mutex
	more    *sync.Cond
	waiting [][]byte
	done    bool
}

func newKeys(to *os.File) *keys {
	k := &keys{}
	k.more = sync.NewCond(&k.mu)
	go func() {
		for {
			k.mu.Lock()
			for len(k.waiting) == 0 && !k.done {
				k.more.Wait()
			}
			if k.done {
				k.mu.Unlock()
				return
			}
			data := k.waiting[0]
			k.waiting = k.waiting[1:]
			k.mu.Unlock()
			if _, err := to.Write(data); err != nil {
				return
			}
		}
	}()
	return k
}

func (k *keys) put(data []byte) {
	k.mu.Lock()
	if !k.done {
		k.waiting = append(k.waiting, data)
	}
	k.mu.Unlock()
	k.more.Signal()
}

func (k *keys) end() {
	k.mu.Lock()
	k.done, k.waiting = true, nil
	k.mu.Unlock()
	k.more.Signal()
}

// wire is the one stream to the app, which every tab writes its frames to.
type wire struct {
	out  io.Writer
	lock sync.Mutex
}

func (w *wire) frame(kind byte, tab uint32, payload []byte) {
	w.lock.Lock()
	defer w.lock.Unlock()
	header := [9]byte{kind}
	binary.BigEndian.PutUint32(header[1:], tab)
	binary.BigEndian.PutUint32(header[5:], uint32(len(payload)))
	w.out.Write(header[:])
	w.out.Write(payload)
}

// backend is one tab: its folder and variables, and the program running in it.
type backend struct {
	lang string // the app's locale, for a machine that sets none
	wire *wire
	tab  uint32
	gone atomic.Bool // the app closed the tab: nothing more is said about it

	mu      sync.Mutex // guards everything below
	shell   Shell
	bridge  bridge
	current *running
}

func (b *backend) frame(kind byte, payload []byte) {
	if !b.gone.Load() {
		b.wire.frame(kind, b.tab, payload)
	}
}

// typed hands what the user typed to the running program.
func (b *backend) typed(data []byte) {
	b.mu.Lock()
	if b.current != nil {
		b.current.keys.put(data)
	}
	b.mu.Unlock()
}

// hangUp ends what runs in the tab, as closing a terminal window does.
func (b *backend) hangUp() {
	b.gone.Store(true)
	b.mu.Lock()
	if b.current != nil && b.current.cmd.Process != nil {
		syscall.Kill(-b.current.cmd.Process.Pid, syscall.SIGHUP)
		b.current.master.Close()
	}
	b.mu.Unlock()
}

func (b *backend) send(m message) {
	data, _ := json.Marshal(m)
	b.frame('J', data)
}

func (b *backend) reply(id int, m message) {
	m.Re = &id
	b.send(m)
}

// sendState tells the app the folder and variables as they are now. Call with mu held.
func (b *backend) sendState() {
	env := map[string]string{}
	for k, v := range b.shell.Env {
		env[k] = v
	}
	last := b.shell.LastExit
	b.send(message{Ev: "state", Cwd: b.shell.Cwd, Home: b.shell.home(), Shell: b.bridge.name, Env: env, LastExit: &last})
}

func main() {
	if len(os.Args) > 1 && os.Args[1] == "--version" {
		os.Stdout.WriteString(Version + "\n")
		return
	}
	out := &wire{out: os.Stdout}
	shell := findBridge()
	tabs := map[uint32]*backend{}
	os.Stdout.WriteString(Magic)

	in := bufio.NewReaderSize(os.Stdin, 64<<10)
	for {
		var header [9]byte
		if _, err := io.ReadFull(in, header[:]); err != nil {
			break
		}
		number := binary.BigEndian.Uint32(header[1:])
		payload := make([]byte, binary.BigEndian.Uint32(header[5:]))
		if _, err := io.ReadFull(in, payload); err != nil {
			break
		}
		b := tabs[number]
		switch header[0] {
		case 'I':
			if b != nil {
				b.typed(payload)
			}
		case 'J':
			var r request
			if json.Unmarshal(payload, &r) != nil {
				continue
			}
			switch {
			case r.Op == "close":
				if b != nil {
					b.hangUp()
					delete(tabs, number)
				}
			case b == nil && r.Op == "init":
				b = &backend{wire: out, tab: number, bridge: shell}
				b.shell = Shell{Env: map[string]string{}, Aliases: map[string]string{}, Chosen: map[string]string{}}
				tabs[number] = b
				b.handle(r)
			case b != nil:
				b.handle(r)
			}
		}
	}
	// The app is gone (it quit, the connection dropped): end what runs in every tab.
	for _, b := range tabs {
		b.hangUp()
	}
}

func (b *backend) handle(r request) {
	switch r.Op {
	case "init":
		b.start(r)
	case "plan":
		b.mu.Lock()
		p := b.shell.plan(r.Text)
		b.mu.Unlock()
		b.reply(r.ID, message{Plan: p})
	case "cycle":
		b.mu.Lock()
		p := b.shell.cycle(r.Text)
		b.mu.Unlock()
		b.reply(r.ID, message{Plan: p})
	case "run":
		b.mu.Lock()
		m := b.run(r)
		b.reply(r.ID, m)
		b.mu.Unlock()
	case "exec":
		b.mu.Lock()
		m := message{Result: "refused"}
		if b.current == nil && len(r.Argv) > 0 {
			env := map[string]string{}
			for k, v := range b.shell.Env {
				env[k] = v
			}
			m = b.spawn(r.Argv[0], r.Argv[1:], env, "", false, r)
		}
		b.reply(r.ID, m)
		b.mu.Unlock()
	case "resize":
		b.mu.Lock()
		if b.current != nil {
			setSize(b.current.master, winsize{r.Rows, r.Cols, r.XPx, r.YPx})
		}
		b.mu.Unlock()
	case "signal":
		b.mu.Lock()
		if b.current != nil {
			b.current.signal(r.Signal)
		}
		b.mu.Unlock()
	case "setenv":
		b.mu.Lock()
		if r.Value == nil {
			delete(b.shell.Env, r.Name)
		} else if isName(r.Name) {
			b.shell.Env[r.Name] = *r.Value
		}
		b.sendState()
		b.mu.Unlock()
	case "list":
		go b.list(r)
	case "names":
		go b.names(r)
	case "capture":
		go b.capture(r)
	case "read":
		go b.read(r)
	case "write":
		go b.write(r)
	case "bytes":
		go b.bytes(r)
	case "cd":
		// The file browser moved to another folder: the tab goes along, without a command.
		b.mu.Lock()
		n := b.shell.goTo(b.shell.absolute(r.Path))
		if !n.Error {
			b.sendState()
		}
		b.reply(r.ID, message{Result: "note", Note: &n})
		b.mu.Unlock()
	case "open":
		// The file browser opened a file: what `view` would answer, without a command.
		b.mu.Lock()
		last := b.shell.LastExit
		m := b.open(&Plan{Name: "view", args: []string{r.Path}}, func(n note) message { return message{Result: "note", Note: &n} })
		if b.shell.LastExit != last {
			// Looking at a file isn't a command: the last one's result stands.
			b.shell.LastExit = last
			b.sendState()
		}
		b.reply(r.ID, m)
		b.mu.Unlock()
	case "rc":
		go b.rc(r)
	case "import":
		go b.importSetup(r)
	case "writerc":
		b.writeRC(r)
	case "reloadrc":
		// The startup file changed (another tab saved it): start over from it.
		b.mu.Lock()
		if b.current == nil {
			for _, problem := range b.setUp(b.lang) {
				b.send(message{Ev: "note", Note: &note{Kind: "error", Text: problem, Error: true}})
			}
			b.sendState()
		}
		b.mu.Unlock()
	}
}

// start gives the tab its variables (the machine's own, then the user's startup file)
// and reports it ready. No shell is started for this.
func (b *backend) start(r request) {
	b.mu.Lock()
	defer b.mu.Unlock()
	problems := b.setUp(r.Lang)
	home := b.shell.home()
	b.shell.Cwd = home
	if info, err := os.Stat(r.Cwd); r.Cwd != "" && err == nil && info.IsDir() {
		b.shell.Cwd = r.Cwd
	}
	b.sendState()
	b.send(message{Ev: "ready"})
	for _, problem := range problems {
		b.send(message{Ev: "note", Note: &note{Kind: "error", Text: problem, Error: true}})
	}
}

// setUp makes the tab's variables and aliases what a new tab's are. Call with mu held.
func (b *backend) setUp(lang string) []string {
	b.lang = lang
	b.shell.Env = baseEnvironment(lang, b.bridge)
	b.shell.Aliases = map[string]string{}
	text, err := os.ReadFile(rcPath(b.shell.home()))
	if err != nil {
		return nil
	}
	return b.shell.readRC(string(text))
}

// run handles a command line. Call with mu held.
func (b *backend) run(r request) message {
	if b.current != nil {
		return message{Result: "refused"}
	}
	s := &b.shell
	text := strings.TrimSpace(r.Text)
	var p *Plan
	if r.Shell {
		p = &Plan{Action: "shell"}
	} else {
		p = s.plan(text)
	}
	done := func(n note) message {
		s.LastExit = 0
		if n.Error {
			s.LastExit = 1
		}
		b.sendState()
		return message{Result: "note", Note: &n}
	}
	switch p.Action {
	case "empty":
		return message{Result: "empty"}
	case "incomplete", "notFound":
		return message{Result: "refused"}
	case "assign":
		for k, v := range p.assign {
			s.Env[k] = v
		}
		return done(note{Kind: "set", Text: "Set " + strings.Join(p.Names, ", ")})
	case "builtin":
		return b.builtin(p, done)
	case "run":
		return b.spawn(p.Path, p.args, p.env, "", false, r)
	default: // shell
		dir, err := os.MkdirTemp("", "swiftty-state-")
		if err != nil {
			return done(note{Kind: "error", Text: err.Error(), Error: true})
		}
		path, args, env := b.bridge.command(text, dir, s.Env, s.Aliases)
		return b.spawn(path, args, env, dir, true, r)
	}
}

func (b *backend) builtin(p *Plan, done func(note) message) message {
	s := &b.shell
	switch p.Name {
	case "cd":
		target := "~"
		if len(p.args) > 0 {
			target = p.args[0]
		}
		var path string
		if target == "-" {
			if s.PrevCwd == "" {
				return done(note{Kind: "error", Text: "No earlier folder to go back to", Error: true})
			}
			path = s.PrevCwd
		} else {
			path = s.absolute(target)
		}
		return done(s.goTo(path))
	case "browse":
		// The app's file browser, on the tab's folder or the one named (which the tab then moves to).
		if len(p.args) > 1 {
			return done(note{Kind: "error", Text: "browse shows one folder: browse ~/projects", Error: true})
		}
		if len(p.args) == 1 {
			if n := s.goTo(s.absolute(p.args[0])); n.Error {
				return done(n)
			}
		}
		s.LastExit = 0
		b.sendState()
		return message{Result: "browse", Path: s.Cwd}
	case "export", "unset", "alias", "unalias":
		if p.Name == "export" && len(p.args) == 0 {
			return message{Result: "variables"}
		}
		return done(s.set(p))
	case "edit", "view":
		return b.open(p, done)
	case "clear":
		return message{Result: "clear"}
	case "exit":
		return message{Result: "exit"}
	}
	return message{Result: "refused"}
}

// open answers a file for the app's editor (edit) or its viewer (view): where it is, how
// large, and its text when it is text of a size to hand over at once. The editor takes
// text only, and opens a file that isn't there yet empty; the viewer takes anything (an
// image, a film, a PDF) and fetches what isn't text itself (see bytes).
func (b *backend) open(p *Plan, done func(note) message) message {
	s := &b.shell
	failed := func(text string) message { return done(note{Kind: "error", Text: text, Error: true}) }
	editing := p.Name == "edit"
	if len(p.args) != 1 {
		if editing {
			return failed("edit opens one file: edit notes.txt")
		}
		return failed("view shows one file: view photo.jpg")
	}
	path := s.absolute(p.args[0])
	shown := s.abbreviated(path)
	info, err := os.Stat(path)
	switch {
	case err == nil && info.IsDir():
		return failed(shown + " is a folder")
	case err == nil && !info.Mode().IsRegular():
		return failed(shown + " isn't a file that can be opened")
	case err == nil && editing && info.Size() > 4<<20:
		return failed(shown + " is too large to edit here (" + strconv.FormatInt(info.Size()>>20, 10) + " MB)")
	case err != nil && !os.IsNotExist(err):
		return failed("Can't open " + shown + ": " + err.(*os.PathError).Err.Error())
	case err != nil && !editing:
		return failed("No file at " + shown)
	case err != nil:
		// A new file: its folder must be there to save it into.
		if parent, err := os.Stat(filepath.Dir(path)); err != nil || !parent.IsDir() {
			return failed("No folder at " + s.abbreviated(filepath.Dir(path)))
		}
		s.LastExit = 0
		b.sendState()
		return message{Result: p.Name, Path: path}
	}
	size := info.Size()
	m := message{Result: p.Name, Path: path, Size: &size}
	if size <= 4<<20 {
		data, err := os.ReadFile(path)
		if err != nil {
			return failed("Can't read " + shown + ": " + err.(*os.PathError).Err.Error())
		}
		if utf8.Valid(data) && bytes.IndexByte(data, 0) < 0 {
			text := string(data)
			m.Out = &text
		}
	} else if file, err := os.Open(path); err != nil {
		return failed("Can't read " + shown + ": " + err.(*os.PathError).Err.Error())
	} else {
		file.Close()
	}
	if editing && m.Out == nil {
		return failed(shown + " isn't a text file")
	}
	s.LastExit = 0
	b.sendState()
	return m
}

// bytes answers a stretch of a file, for the viewer of a tab on another machine: it
// brings the file over piece by piece.
func (b *backend) bytes(r request) {
	b.mu.Lock()
	path := b.shell.absolute(r.Path)
	b.mu.Unlock()
	limit := r.Limit
	if limit <= 0 || limit > 1<<20 {
		limit = 1 << 20
	}
	file, err := os.Open(path)
	if err != nil {
		b.reply(r.ID, message{Result: "refused"})
		return
	}
	defer file.Close()
	piece := make([]byte, limit)
	n, err := file.ReadAt(piece, r.Offset)
	if err != nil && err != io.EOF {
		b.reply(r.ID, message{Result: "refused"})
		return
	}
	// As they are, in a frame of their own kind: 'B' = the request's id (4 bytes), then the bytes.
	answer := make([]byte, 4+n)
	binary.BigEndian.PutUint32(answer, uint32(r.ID))
	copy(answer[4:], piece[:n])
	b.frame('B', answer)
}

// spawn starts a program on a new pseudo-terminal. Call with mu held.
func (b *backend) spawn(path string, args []string, env map[string]string, stateDir string, viaShell bool, r request) message {
	env["PWD"] = b.shell.Cwd
	cmd, master, err := startOnPTY(path, args, envList(env), b.shell.Cwd, winsize{r.Rows, r.Cols, r.XPx, r.YPx})
	if err != nil {
		if stateDir != "" {
			os.RemoveAll(stateDir)
		}
		b.shell.LastExit = 126
		b.sendState()
		said := "Couldn't start " + b.shell.abbreviated(path) + ": " + err.Error()
		if isExecFormat(err) {
			// Swiftty guesses no interpreter: a script says what runs it.
			said = b.shell.abbreviated(path) + " is a script that doesn't say what runs it. Start it with a line like #!/bin/sh, or name the program: sh " + b.shell.abbreviated(path)
		}
		return message{Result: "note", Note: &note{Kind: "error", Text: said, Error: true}}
	}
	run := &running{cmd: cmd, master: master, keys: newKeys(master), viaShell: viaShell, stateDir: stateDir}
	b.current = run

	// Everything the program prints goes to the app as it comes.
	drained := make(chan struct{})
	finished := make(chan struct{})
	go func() {
		defer close(drained)
		// Not before the caller has told the app the command started (it holds mu until then).
		b.mu.Lock()
		b.mu.Unlock()
		buffer := make([]byte, 64<<10)
		for {
			n, err := master.Read(buffer)
			if n > 0 {
				select {
				case <-finished: // the command was reported over; later output belongs to nothing
				default:
					b.frame('O', buffer[:n])
				}
			}
			if err != nil {
				master.Close()
				return
			}
		}
	}()
	go func() {
		code := 0
		if err := cmd.Wait(); err != nil {
			code = -1
			if exit, ok := err.(*exec.ExitError); ok {
				status := exit.Sys().(syscall.WaitStatus)
				if status.Signaled() {
					code = 128 + int(status.Signal())
				} else {
					code = status.ExitStatus()
				}
			}
		}
		// What it printed last comes first. A background job it left behind may hold the
		// terminal open; don't wait for that.
		select {
		case <-drained:
		case <-time.After(300 * time.Millisecond):
		}
		b.mu.Lock()
		close(finished)
		if run.stateDir != "" {
			if snap := readSnapshot(run.stateDir); snap != nil {
				b.shell.Env = snap.env
				if info, err := os.Stat(snap.cwd); snap.cwd != "" && snap.cwd != b.shell.Cwd && err == nil && info.IsDir() {
					b.shell.PrevCwd, b.shell.Cwd = b.shell.Cwd, snap.cwd
				}
			}
			os.RemoveAll(run.stateDir)
		}
		b.shell.LastExit = code
		run.keys.end()
		b.current = nil
		b.sendState()
		b.send(message{Ev: "exit", Code: &code})
		b.mu.Unlock()
	}()
	return message{Result: "started", ViaShell: viaShell}
}

// list answers what is in a folder, for completion.
func (b *backend) list(r request) {
	dir := "/"
	if r.Dir != "" {
		b.mu.Lock()
		dir = b.shell.absolute(r.Dir)
		b.mu.Unlock()
	}
	items, err := os.ReadDir(dir)
	if err != nil {
		b.reply(r.ID, message{})
		return
	}
	wanted := strings.ToLower(r.Prefix)
	out := []entry{}
	for _, item := range items {
		name := item.Name()
		if wanted != "" && !strings.HasPrefix(strings.ToLower(name), wanted) {
			continue
		}
		full := strings.TrimSuffix(dir, "/") + "/" + name
		isDir := item.IsDir()
		if item.Type()&os.ModeSymlink != 0 {
			if info, err := os.Stat(full); err == nil {
				isDir = info.IsDir()
			}
		}
		out = append(out, entry{Name: name, Dir: isDir, Exec: !isDir && syscall.Access(full, 1) == nil})
		if r.Limit > 0 && len(out) >= r.Limit {
			break
		}
	}
	b.reply(r.ID, message{Entries: &out})
}

// names answers which programs several folders hold (the PATH), in one round trip.
func (b *backend) names(r request) {
	seen := map[string]bool{}
	for _, dir := range r.Dirs {
		items, err := os.ReadDir(dir)
		if err != nil {
			continue
		}
		for _, item := range items {
			if !item.IsDir() && !seen[item.Name()] && syscall.Access(dir+"/"+item.Name(), 1) == nil {
				seen[item.Name()] = true
			}
		}
	}
	out := make([]string, 0, len(seen))
	for name := range seen {
		out = append(out, name)
	}
	sort.Strings(out)
	b.reply(r.ID, message{Names: &out})
}

// capture runs a program without a terminal and answers what it printed: how plugins
// ask the tab's machine things (which branch, which containers). It runs in the tab's
// folder with its variables; what it prints to its error output is dropped.
func (b *backend) capture(r request) {
	failed := 127
	if len(r.Argv) == 0 {
		b.reply(r.ID, message{Code: &failed})
		return
	}
	b.mu.Lock()
	env := map[string]string{}
	for k, v := range b.shell.Env {
		env[k] = v
	}
	cwd := b.shell.Cwd
	if r.Dir != "" {
		cwd = b.shell.absolute(r.Dir)
	}
	path := r.Argv[0]
	if strings.Contains(path, "/") {
		path = b.shell.absolute(path)
	} else if found := b.shell.candidates(path, env["PATH"]); len(found) > 0 {
		path = found[0]
	} else {
		path = ""
	}
	b.mu.Unlock()
	if path == "" {
		b.reply(r.ID, message{Code: &failed})
		return
	}
	env["PWD"] = cwd
	limit := r.Limit
	if limit <= 0 || limit > 4<<20 {
		limit = 1 << 20
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, r.Argv[1:]...)
	cmd.Env = envList(env)
	cmd.Dir = cwd
	// Its own group, so a program that outlives the wait goes with its children.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	cmd.WaitDelay = time.Second
	data, err := cmd.Output()
	code := 0
	if err != nil {
		code = -1
		if exit, ok := err.(*exec.ExitError); ok && exit.ExitCode() >= 0 {
			code = exit.ExitCode()
		}
	}
	if len(data) > limit {
		data = data[:limit]
	}
	out := strings.ToValidUTF8(string(data), "\uFFFD")
	b.reply(r.ID, message{Out: &out, Code: &code})
}

// read answers a text file's contents (up to a megabyte), or nothing when it can't be read.
func (b *backend) read(r request) {
	b.mu.Lock()
	path := b.shell.absolute(r.Path)
	b.mu.Unlock()
	file, err := os.Open(path)
	if err != nil {
		b.reply(r.ID, message{})
		return
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, 1<<20))
	if err != nil {
		b.reply(r.ID, message{})
		return
	}
	out := strings.ToValidUTF8(string(data), "\uFFFD")
	b.reply(r.ID, message{Out: &out})
}

// write saves a text file for a plugin (its folders are made when missing).
func (b *backend) write(r request) {
	b.mu.Lock()
	path := b.shell.absolute(r.Path)
	b.mu.Unlock()
	if r.Path == "" {
		b.reply(r.ID, message{Result: "refused"})
		return
	}
	os.MkdirAll(filepath.Dir(path), 0o755)
	if err := os.WriteFile(path, []byte(r.Text), 0o644); err != nil {
		b.reply(r.ID, message{Result: "refused", Note: &note{Kind: "error", Text: err.Error(), Error: true}})
		return
	}
	b.reply(r.ID, message{Result: "written", Path: path})
}

// rc answers the startup file as it is (nothing when there is none), where it lives,
// and the shell whose setup could be brought over.
func (b *backend) rc(r request) {
	b.mu.Lock()
	path := rcPath(b.shell.home())
	shell := loginShell(b.shell.Env)
	b.mu.Unlock()
	m := message{Path: path, Shell: shell.name}
	if data, err := os.ReadFile(path); err == nil {
		out := string(data)
		m.Out = &out
	}
	b.reply(r.ID, m)
}

// importSetup reads what the user's zsh or bash sets up at login, once, and answers it
// as a startup file for Swiftty. Nothing is written: the app shows it first.
func (b *backend) importSetup(r request) {
	b.mu.Lock()
	base := baseEnvironment(b.lang, b.bridge)
	b.mu.Unlock()
	shell := loginShell(base)
	if shell.name == "" {
		b.reply(r.ID, message{})
		return
	}
	found := shell.importSnapshot(base, base["HOME"])
	if found == nil {
		b.reply(r.ID, message{Shell: shell.name})
		return
	}
	out := rcText(base, found, shell.name)
	b.reply(r.ID, message{Shell: shell.name, Out: &out})
}

// writeRC saves the startup file and makes the tab what a new tab would now be.
func (b *backend) writeRC(r request) {
	b.mu.Lock()
	defer b.mu.Unlock()
	path := rcPath(b.shell.home())
	if err := os.WriteFile(path, []byte(r.Text), 0o644); err != nil {
		b.reply(r.ID, message{Result: "note", Note: &note{Kind: "error", Text: "Couldn't write " + b.shell.abbreviated(path) + ": " + err.Error(), Error: true}})
		return
	}
	problems := b.setUp(b.lang)
	b.sendState()
	m := message{Result: "written", Path: path}
	if len(problems) > 0 {
		m.Note = &note{Kind: "error", Text: strings.Join(problems, "\n"), Error: true}
	}
	b.reply(r.ID, m)
}
