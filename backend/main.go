// swiftty-backend is the half of Swiftty that runs where the commands run: on this
// Mac, or on a server reached over ssh. It holds a tab's shell state, reads command
// lines, starts programs on pseudo-terminals and lists files for completion. The app
// talks to it over its standard input and output:
//
//	frame = kind (1 byte) + length (4 bytes, big endian) + payload
//	'J'   a JSON message (requests carry "id", replies "re", events "ev")
//	'O'   what the running program printed        (backend → app)
//	'I'   what the user typed for it              (app → backend)
//
// One backend serves one tab. When its input closes, it ends what runs and exits.
package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Version names the protocol; the app installs the backend on servers under this name.
const Version = "1"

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
	Boot   *boot    `json:"boot"`
}

// boot is the environment a tab starts with: what the user's shell sets up at login.
// The app keeps the last one per machine and hands it to new tabs, so they start at once.
type boot struct {
	Env       map[string]string `json:"env"`
	Aliases   map[string]string `json:"aliases"`
	Functions []string          `json:"functions"`
}

type note struct {
	Kind  string `json:"kind"` // folder, set, removed, variables, error
	Text  string `json:"text"`
	Error bool   `json:"error"`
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
	Boot     *boot             `json:"boot,omitempty"`
}

type running struct {
	cmd      *exec.Cmd
	master   *os.File
	viaShell bool
	stateDir string
}

type backend struct {
	out     io.Writer
	outLock sync.Mutex

	mu      sync.Mutex // guards everything below
	shell   Shell
	bridge  bridge
	current *running
	// touched is set once the tab's folder or variables were changed by the user.
	touched bool
}

func (b *backend) frame(kind byte, payload []byte) {
	b.outLock.Lock()
	defer b.outLock.Unlock()
	header := [5]byte{kind}
	binary.BigEndian.PutUint32(header[1:], uint32(len(payload)))
	b.out.Write(header[:])
	b.out.Write(payload)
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
	b := &backend{out: os.Stdout, bridge: findBridge()}
	b.shell = Shell{Env: map[string]string{}, Aliases: map[string]string{}, Functions: map[string]bool{}, Chosen: map[string]string{}}
	os.Stdout.WriteString(Magic)

	in := bufio.NewReaderSize(os.Stdin, 64<<10)
	for {
		var header [5]byte
		if _, err := io.ReadFull(in, header[:]); err != nil {
			break
		}
		payload := make([]byte, binary.BigEndian.Uint32(header[1:]))
		if _, err := io.ReadFull(in, payload); err != nil {
			break
		}
		switch header[0] {
		case 'I':
			b.mu.Lock()
			if b.current != nil {
				b.current.master.Write(payload)
			}
			b.mu.Unlock()
		case 'J':
			var r request
			if json.Unmarshal(payload, &r) == nil {
				b.handle(r)
			}
		}
	}
	// The app is gone (the tab closed, the connection dropped): end what runs, as
	// closing a terminal window does.
	b.mu.Lock()
	if b.current != nil && b.current.cmd.Process != nil {
		syscall.Kill(-b.current.cmd.Process.Pid, syscall.SIGHUP)
	}
	b.mu.Unlock()
}

func (b *backend) handle(r request) {
	switch r.Op {
	case "init":
		go b.start(r)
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
	case "setenv":
		b.mu.Lock()
		b.touched = true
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
	case "sh":
		go b.sh(r)
	}
}

// start reads the user's environment and reports the tab ready.
func (b *backend) start(r request) {
	base := map[string]string{}
	for _, kv := range os.Environ() {
		if eq := strings.IndexByte(kv, '='); eq > 0 {
			base[kv[:eq]] = kv[eq+1:]
		}
	}
	base["TERM"] = "xterm-256color"
	base["COLORTERM"] = "truecolor"
	base["TERM_PROGRAM"] = "Swiftty"
	if base["LANG"] == "" && base["LC_ALL"] == "" && r.Lang != "" {
		base["LANG"] = r.Lang
	}
	home := base["HOME"]
	if home == "" {
		home, _ = os.UserHomeDir()
		base["HOME"] = home
	}
	if b.bridge.name != "sh" || base["SHELL"] == "" {
		base["SHELL"] = b.bridge.path
	}
	apply := func(env map[string]string, aliases map[string]string, functions map[string]bool) {
		b.shell.Env, b.shell.Aliases, b.shell.Functions = env, aliases, functions
	}
	b.mu.Lock()
	b.shell.Cwd = home
	if info, err := os.Stat(r.Cwd); r.Cwd != "" && err == nil && info.IsDir() {
		b.shell.Cwd = r.Cwd
	}
	early := r.Boot != nil && r.Boot.Env["PATH"] != ""
	if early {
		// The app has seen this machine's environment before: the tab is ready now.
		functions := map[string]bool{}
		for _, f := range r.Boot.Functions {
			functions[f] = true
		}
		if r.Boot.Aliases == nil {
			r.Boot.Aliases = map[string]string{}
		}
		apply(r.Boot.Env, r.Boot.Aliases, functions)
		b.sendState()
		b.send(message{Ev: "ready"})
	}
	b.mu.Unlock()

	// Read it from the user's shell (again): startup files may have changed.
	snap := b.bridge.startupSnapshot(base, home)
	names := make([]string, 0, len(snap.functions))
	for f := range snap.functions {
		names = append(names, f)
	}
	sort.Strings(names)
	fresh := &boot{Env: map[string]string{}, Aliases: map[string]string{}, Functions: names}
	for k, v := range snap.env {
		fresh.Env[k] = v
	}
	for k, v := range snap.aliases {
		fresh.Aliases[k] = v
	}

	b.mu.Lock()
	// Not over what the user has done in the tab meanwhile.
	if !early || (!b.touched && b.current == nil) {
		apply(snap.env, snap.aliases, snap.functions)
		b.sendState()
	}
	b.send(message{Ev: "boot", Boot: fresh})
	if !early {
		b.send(message{Ev: "ready"})
	}
	b.mu.Unlock()
}

// run handles a command line. Call with mu held.
func (b *backend) run(r request) message {
	if b.current != nil {
		return message{Result: "refused"}
	}
	b.touched = true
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
		path, args, env := b.bridge.command(text, dir, s.Env, false)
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
		info, err := os.Stat(path)
		if err != nil || !info.IsDir() {
			return done(note{Kind: "error", Text: "No folder at " + s.abbreviated(path), Error: true})
		}
		if syscall.Access(path, 1) != nil {
			return done(note{Kind: "error", Text: "No permission to open " + s.abbreviated(path), Error: true})
		}
		if path != s.Cwd {
			s.PrevCwd, s.Cwd = s.Cwd, path
		}
		return done(note{Kind: "folder", Text: s.abbreviated(path)})
	case "export":
		if len(p.args) == 0 {
			return message{Result: "variables"}
		}
		var names []string
		for _, arg := range p.args {
			eq := strings.IndexByte(arg, '=')
			if eq < 0 {
				continue
			}
			if !isName(arg[:eq]) {
				return done(note{Kind: "error", Text: arg[:eq] + " can't be a variable's name", Error: true})
			}
			s.Env[arg[:eq]] = arg[eq+1:]
			names = append(names, arg[:eq])
		}
		if len(names) == 0 {
			return done(note{Kind: "set", Text: "Nothing to set"})
		}
		return done(note{Kind: "set", Text: "Set " + strings.Join(names, ", ")})
	case "unset":
		var known []string
		for _, name := range p.args {
			if _, ok := s.Env[name]; ok {
				delete(s.Env, name)
				known = append(known, name)
			}
		}
		if len(known) == 0 {
			return done(note{Kind: "removed", Text: "Nothing to remove"})
		}
		return done(note{Kind: "removed", Text: "Removed " + strings.Join(known, ", ")})
	case "clear":
		return message{Result: "clear"}
	case "exit":
		return message{Result: "exit"}
	}
	return message{Result: "refused"}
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
		return message{Result: "note", Note: &note{Kind: "error", Text: "Couldn't start " + path + ": " + err.Error(), Error: true}}
	}
	run := &running{cmd: cmd, master: master, viaShell: viaShell, stateDir: stateDir}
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
				b.shell.Env, b.shell.Aliases, b.shell.Functions = snap.env, snap.aliases, snap.functions
				if info, err := os.Stat(snap.cwd); snap.cwd != "" && snap.cwd != b.shell.Cwd && err == nil && info.IsDir() {
					b.shell.PrevCwd, b.shell.Cwd = b.shell.Cwd, snap.cwd
				}
			}
			os.RemoveAll(run.stateDir)
		}
		b.shell.LastExit = code
		b.current = nil
		b.sendState()
		b.send(message{Ev: "exit", Code: &code})
		b.mu.Unlock()
	}()
	return message{Result: "started", ViaShell: viaShell}
}

// list answers what is in a folder, for completion.
func (b *backend) list(r request) {
	dir := r.Dir
	if dir == "" {
		dir = "/"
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

// sh runs a small script (the plugins' probes) in the tab's folder with its variables.
func (b *backend) sh(r request) {
	b.mu.Lock()
	env := map[string]string{}
	for k, v := range b.shell.Env {
		env[k] = v
	}
	cwd := b.shell.Cwd
	b.mu.Unlock()
	env["PWD"] = cwd
	cmd := exec.Command("/bin/sh", "-c", r.Script)
	cmd.Env = envList(env)
	cmd.Dir = cwd
	data, _ := cmd.Output()
	out := string(data)
	b.reply(r.ID, message{Out: &out})
}
