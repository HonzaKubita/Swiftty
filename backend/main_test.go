package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// How long a test waits for something the backend should do at once.
const soon = 10 * time.Second

type heard struct {
	kind    byte
	tab     uint32
	payload []byte
	message message // of a 'J' frame
}

// app stands in for the Mac app: it sends frames to a backend running in this process
// and collects what comes back.
type app struct {
	t      *testing.T
	to     io.WriteCloser
	from   chan heard
	held   []heard // read from the backend and not yet asked for
	nextID int

	// For a backend in this process: what serve returned, and how to tell it to go.
	served chan error
	told   chan os.Signal
	// For a backend that is a process of its own.
	process *exec.Cmd
	said    *bytes.Buffer // its error output
}

// newApp reads what a backend sends from now on. pace, when given, is called before
// each frame is read, with the frame read before it: an app that is behind.
func newApp(t *testing.T, to io.WriteCloser, from io.Reader, pace func(last heard)) *app {
	a := &app{t: t, to: to, from: make(chan heard, 1<<16)}
	go func() {
		defer close(a.from)
		var last heard
		for {
			if pace != nil {
				pace(last)
			}
			var header [9]byte
			if _, err := io.ReadFull(from, header[:]); err != nil {
				return
			}
			h := heard{kind: header[0], tab: binary.BigEndian.Uint32(header[1:])}
			h.payload = make([]byte, binary.BigEndian.Uint32(header[5:]))
			if _, err := io.ReadFull(from, h.payload); err != nil {
				return
			}
			if h.kind == 'J' {
				if err := json.Unmarshal(h.payload, &h.message); err != nil {
					t.Errorf("the backend sent JSON that can't be read: %v", err)
				}
			}
			a.from <- h
			last = h
		}
	}()
	return a
}

// A home folder of its own for a backend, so the tests don't see the real startup file.
func ownHome(t *testing.T) string {
	home, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", home)
	t.Setenv("PATH", "/usr/bin:/bin")
	return home
}

// startApp starts a backend in this process.
func startApp(t *testing.T, pace func(last heard)) *app {
	ownHome(t)
	toBackend, to := io.Pipe()
	fromBackend, out := io.Pipe()
	a := newApp(t, to, fromBackend, pace)
	a.served, a.told = make(chan error, 1), make(chan os.Signal, 1)
	l := &link{wire: newWire(out), bridge: findBridge(ownEnvironment()), tabs: map[uint32]*backend{}}
	go func() {
		a.served <- l.serve(toBackend, a.told)
		out.Close()
	}()
	t.Cleanup(func() {
		to.Close()
		// Whatever the test left running is hung up; what the backend still says is read
		// so that it isn't held up saying it.
		for range a.from {
		}
	})
	return a
}

// TestMain lets the test program be the backend itself: that is how the tests get a
// backend that is a real process (see startProcess), wherever the tests were built.
func TestMain(m *testing.M) {
	if os.Getenv("SWIFTTY_BACKEND_ITSELF") != "" {
		main()
		return
	}
	os.Exit(m.Run())
}

// startProcess starts a backend as a process of its own, with pipes for its streams.
// The returned function closes the app's end of the backend's output.
func startProcess(t *testing.T) (*app, func()) {
	home := ownHome(t)
	cmd := exec.Command(os.Args[0])
	cmd.Env = []string{"SWIFTTY_BACKEND_ITSELF=1", "HOME=" + home, "PATH=/usr/bin:/bin"}
	to, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	from, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	said := &bytes.Buffer{}
	cmd.Stderr = said
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { cmd.Process.Kill() })
	magic := make([]byte, len(Magic))
	if _, err := io.ReadFull(from, magic); err != nil || string(magic) != Magic {
		t.Fatalf("the backend's first words were %q (%v)", magic, err)
	}
	a := newApp(t, to, from, nil)
	a.process, a.said = cmd, said
	return a, func() { from.Close() }
}

// eventually waits for something that should come to be, and fails the test when it doesn't.
func eventually(t *testing.T, what string, is func() bool) {
	t.Helper()
	for began := time.Now(); !is(); time.Sleep(5 * time.Millisecond) {
		if time.Since(began) > soon {
			t.Fatalf("%s: not within %v", what, soon)
		}
	}
}

func exists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

func (a *app) frame(kind byte, tab uint32, payload []byte) {
	a.t.Helper()
	header := [9]byte{kind}
	binary.BigEndian.PutUint32(header[1:], tab)
	binary.BigEndian.PutUint32(header[5:], uint32(len(payload)))
	if _, err := a.to.Write(append(header[:], payload...)); err != nil {
		a.t.Fatalf("the backend stopped reading: %v", err)
	}
}

// send sends a request that asks for no answer.
func (a *app) send(tab uint32, request string) { a.frame('J', tab, []byte(request)) }

// ask sends a request with an id of its own and returns the id. The request is a JSON
// object without its closing brace's id: `{"op":"plan","text":"ls"}`.
func (a *app) ask(tab uint32, request string) int {
	a.nextID++
	a.send(tab, strings.TrimSuffix(request, "}")+`,"id":`+strconv.Itoa(a.nextID)+"}")
	return a.nextID
}

// next waits for the first frame that is what the test is after, and returns it. Frames
// before it stay held for a later next; they are never passed over for good.
func (a *app) next(what string, wanted func(heard) bool) heard {
	a.t.Helper()
	for i, h := range a.held {
		if wanted(h) {
			a.held = append(a.held[:i:i], a.held[i+1:]...)
			return h
		}
	}
	late := time.After(soon)
	for {
		select {
		case h, open := <-a.from:
			if !open {
				a.t.Fatalf("the backend closed before %s", what)
			}
			if wanted(h) {
				return h
			}
			a.held = append(a.held, h)
		case <-late:
			a.t.Fatalf("no %s within %v", what, soon)
		}
	}
}

func (a *app) reply(id int) message {
	a.t.Helper()
	return a.next("reply to "+strconv.Itoa(id), func(h heard) bool { return h.kind == 'J' && h.message.Re != nil && *h.message.Re == id }).message
}

func (a *app) event(tab uint32, name string) message {
	a.t.Helper()
	return a.next(name+" event", func(h heard) bool { return h.kind == 'J' && h.tab == tab && h.message.Ev == name }).message
}

// open opens a tab and waits until it is ready.
func (a *app) open(tab uint32, cwd string) {
	a.t.Helper()
	a.send(tab, `{"op":"init","cwd":`+strconv.Quote(cwd)+`}`)
	a.event(tab, "state")
	a.event(tab, "ready")
}

// untilExit reads frames until the tab's exit event, and returns them all in the order
// they came (held ones first).
func (a *app) untilExit(tab uint32) []heard {
	a.t.Helper()
	all := a.held
	a.held = nil
	for _, h := range all {
		if h.kind == 'J' && h.tab == tab && h.message.Ev == "exit" {
			a.t.Fatalf("an exit was already held")
		}
	}
	late := time.After(3 * soon)
	for {
		select {
		case h, open := <-a.from:
			if !open {
				a.t.Fatalf("the backend closed before the exit")
			}
			all = append(all, h)
			if h.kind == 'J' && h.tab == tab && h.message.Ev == "exit" {
				return all
			}
		case <-late:
			a.t.Fatalf("no exit within %v", 3*soon)
		}
	}
}

func output(frames []heard, tab uint32) string {
	var out bytes.Buffer
	for _, h := range frames {
		if h.kind == 'O' && h.tab == tab {
			out.Write(h.payload)
		}
	}
	return out.String()
}

// alive says whether a process is still there (a zombie counts: it hasn't been collected).
func alive(pid int) bool { return syscall.Kill(pid, 0) != syscall.ESRCH }

func argv(args ...string) string {
	data, _ := json.Marshal(args)
	return string(data)
}

// MARK: Frames

func TestFramesAreChecked(t *testing.T) {
	frame := func(kind byte, tab, length uint32, payload string) io.Reader {
		header := [9]byte{kind}
		binary.BigEndian.PutUint32(header[1:], tab)
		binary.BigEndian.PutUint32(header[5:], length)
		return strings.NewReader(string(header[:]) + payload)
	}
	kind, tab, payload, err := readFrame(frame('I', 7, 5, "hello and more"))
	expect(t, []any{kind, tab, string(payload), err}, []any{byte('I'), uint32(7), "hello", nil})
	_, _, payload, err = readFrame(frame('J', 1, 0, ""))
	expect(t, []any{len(payload), err}, []any{0, nil})

	// The stream closed: between frames, or in the middle of one.
	_, _, _, err = readFrame(strings.NewReader(""))
	expect(t, err, io.EOF)
	_, _, _, err = readFrame(strings.NewReader("J\x00\x00"))
	expect(t, err, io.ErrUnexpectedEOF)
	_, _, _, err = readFrame(frame('J', 1, 10, "short"))
	expect(t, err, io.ErrUnexpectedEOF)

	// Not frames: a length nothing sends (and that must not be made room for), a kind
	// that isn't the app's to send.
	var notOne errFrame
	_, _, _, err = readFrame(frame('J', 1, maxFrame+1, ""))
	if !errors.As(err, &notOne) {
		t.Errorf("a frame of %d bytes: %v", maxFrame+1, err)
	}
	_, _, _, err = readFrame(frame('J', 1, 0xFFFFFFFF, ""))
	if !errors.As(err, &notOne) {
		t.Errorf("a frame of 4 GB: %v", err)
	}
	for _, kind := range []byte{'O', 'B', 'x', 0} {
		if _, _, _, err = readFrame(frame(kind, 1, 0, "")); !errors.As(err, &notOne) {
			t.Errorf("a frame of kind %q: %v", kind, err)
		}
	}
}

func TestAFrameThatIsNotOneEndsTheBackend(t *testing.T) {
	a := startApp(t, nil)
	a.open(1, "/")
	id := a.ask(1, `{"op":"exec","argv":`+argv("/bin/cat")+`}`)
	expect(t, a.reply(id).Result, "started")
	a.frame('?', 1, nil)
	select {
	case err := <-a.served:
		var notOne errFrame
		if !errors.As(err, &notOne) {
			t.Errorf("served ended with %v", err)
		}
	case <-time.After(soon):
		t.Fatal("the backend went on after a frame that isn't one")
	}
}

func TestAWriteThatFailsStopsTheStream(t *testing.T) {
	out := &failing{after: 1}
	w := newWire(out)
	w.frame('O', 1, []byte("one"))
	w.frame('O', 1, []byte("two"))
	w.frame('O', 1, []byte("three"))
	// The header went out and the payload didn't: nothing may follow that half frame.
	expect(t, []any{out.writes, w.failure().Error()}, []any{2, "gone"})
	// Whoever serves the app hears of it, ends what runs and says why.
	in, _ := io.Pipe()
	defer in.Close()
	l := &link{wire: w, tabs: map[uint32]*backend{}}
	err := l.serve(in, nil)
	if err == nil || !strings.Contains(err.Error(), "the stream to the app broke: gone") {
		t.Errorf("serve ended with %v", err)
	}
}

func TestBeingToldToGoEndsInOrder(t *testing.T) {
	a := startApp(t, nil)
	a.open(1, "/")
	id := a.ask(1, `{"op":"exec","cols":80,"rows":24,"argv":`+argv("/bin/sh", "-c", "echo $$; exec cat")+`}`)
	a.reply(id)
	pid, _ := strconv.Atoi(strings.TrimSpace(string(a.next("the program's number", func(h heard) bool { return h.kind == 'O' }).payload)))
	a.told <- syscall.SIGTERM
	select {
	case err := <-a.served:
		expect(t, err, nil)
	case <-time.After(soon):
		t.Fatal("the backend didn't go when told to")
	}
	expect(t, alive(pid), false)
}

type failing struct{ after, writes int }

func (f *failing) Write(p []byte) (int, error) {
	f.writes++
	if f.writes > f.after {
		return 0, errors.New("gone")
	}
	return len(p), nil
}

// MARK: Requests

func TestEveryRequestWithAnIDIsAnswered(t *testing.T) {
	a := startApp(t, nil)
	a.open(1, "/")
	refusedWith := func(id int, part string) {
		t.Helper()
		m := a.reply(id)
		if m.Result != "refused" || m.Note == nil || !m.Note.Error || !strings.Contains(m.Note.Text, part) {
			t.Errorf("got %q %+v, want it refused with %q", m.Result, m.Note, part)
		}
	}
	refusedWith(a.ask(1, `{"op":"teleport"}`), `"teleport"`)
	refusedWith(a.ask(9, `{"op":"plan","text":"ls"}`), "isn't open")
	refusedWith(a.ask(9, `{"op":"close"}`), "isn't open")
	// Not a request, but its id can be read.
	refusedWith(a.ask(1, `{"op":"plan","cols":"wide"}`), "couldn't read")
	refusedWith(a.ask(1, `{"op":"resize","cols":80,"rows":24}`), "Nothing is running")
	refusedWith(a.ask(1, `{"op":"signal","signal":"INT"}`), "Nothing is running")
	refusedWith(a.ask(1, `{"op":"signal","signal":"STOP"}`), "no signal")
	refusedWith(a.ask(1, `{"op":"setenv","name":"1X","value":"y"}`), "variable's name")
	refusedWith(a.ask(1, `{"op":"write","text":"x"}`), "No file")
	refusedWith(a.ask(1, `{"op":"bytes","path":"/nonexistent/file"}`), "Can't read")
	for _, request := range []string{
		`{"op":"setenv","name":"SWIFT_T","value":"1"}`, `{"op":"reloadrc"}`, `{"op":"init","cwd":"/usr"}`,
	} {
		expect(t, []string{request, a.reply(a.ask(1, request)).Result}, []string{request, "done"})
	}
	// Without an id nothing comes back, and the backend goes on: the next answer is the next question's.
	a.send(1, `{"op":"teleport"}`)
	a.send(1, `not json at all`)
	a.send(9, `{"op":"resize","cols":80,"rows":24}`)
	a.frame('I', 9, []byte("typed into no tab"))
	id := a.ask(1, `{"op":"plan","text":"ls -l | wc"}`)
	m := a.reply(id)
	expect(t, []string{m.Plan.Action, m.Plan.Message}, []string{"shell", "a pipe"})
	for _, h := range a.held {
		if h.message.Re != nil {
			t.Errorf("an answer nobody asked for: %s", h.payload)
		}
	}
	// A tab says it closed, when asked to say so; after that it isn't open.
	expect(t, a.reply(a.ask(1, `{"op":"close"}`)).Result, "done")
	refusedWith(a.ask(1, `{"op":"plan","text":"ls"}`), "isn't open")
}

func TestATabStartsInAPlainFolder(t *testing.T) {
	a := startApp(t, nil)
	home := os.Getenv("HOME")
	os.MkdirAll(home+"/sub/deeper", 0o755)
	for tab, c := range map[uint32][2]string{
		1: {home + "/sub/../sub//deeper/", home + "/sub/deeper"},
		2: {"sub", home}, // not absolute: there is nothing to read it against
		3: {home + "/nothing-here", home},
		4: {"", home},
	} {
		a.send(tab, `{"op":"init","cwd":`+strconv.Quote(c[0])+`}`)
		expect(t, []any{c[0], a.event(tab, "state").Cwd}, []any{c[0], c[1]})
	}
	// A line for a real shell moves the tab to where the shell ended up, in the plain form too.
	id := a.ask(1, `{"op":"run","text":"cd ../.. && cd ./sub//","cols":80,"rows":24}`)
	expect(t, a.reply(id).ViaShell, true)
	a.untilExit(1)
	id = a.ask(1, `{"op":"capture","argv":["pwd"]}`)
	expect(t, *a.reply(id).Out, home+"/sub\n")
}

func TestAStartupFileThatCannotBeReadIsSaid(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("root reads everything")
	}
	a := startApp(t, nil)
	rc := rcPath(os.Getenv("HOME"))
	os.WriteFile(rc, []byte("export A=1\n"), 0o000)
	a.send(1, `{"op":"init"}`)
	said := a.event(1, "note").Note
	if !said.Error || !strings.HasPrefix(said.Text, ".swifttyrc can't be read: ") {
		t.Errorf("got %+v", said)
	}
	m := a.reply(a.ask(1, `{"op":"rc"}`))
	if m.Out != nil || m.Note == nil || !m.Note.Error {
		t.Errorf("an unreadable startup file was answered like none: %+v", m)
	}
	// None at all is no problem.
	os.Remove(rc)
	m = a.reply(a.ask(1, `{"op":"rc"}`))
	expect(t, []any{m.Out, m.Note, m.Path}, []any{(*string)(nil), (*note)(nil), rc})
}

func TestLookingAtAFileIsNotACommand(t *testing.T) {
	a := startApp(t, nil)
	home := os.Getenv("HOME")
	os.WriteFile(home+"/notes.txt", []byte("hello\n"), 0o644)
	a.open(1, home)
	// A command that fails leaves 1 behind.
	a.reply(a.ask(1, `{"op":"run","text":"cd nothing-here"}`))
	expect(t, *a.event(1, "state").LastExit, 1)
	a.held = nil
	// The file browser opening a file, and failing to open another, change nothing.
	m := a.reply(a.ask(1, `{"op":"open","path":"notes.txt"}`))
	expect(t, []any{m.Result, *m.Out, m.Path}, []any{"view", "hello\n", home + "/notes.txt"})
	m = a.reply(a.ask(1, `{"op":"open","path":"nothing-here"}`))
	expect(t, []any{m.Result, m.Note.Error}, []any{"note", true})
	for _, h := range a.held {
		if h.message.Ev == "state" {
			t.Errorf("opening a file changed the tab's state: %s", h.payload)
		}
	}
	// As a command it counts.
	m = a.reply(a.ask(1, `{"op":"run","text":"view notes.txt"}`))
	expect(t, m.Result, "view")
	expect(t, *a.event(1, "state").LastExit, 0)
}

func TestNamesReadsThePathAsACommandIsLookedUp(t *testing.T) {
	a := startApp(t, nil)
	home := os.Getenv("HOME")
	os.MkdirAll(home+"/bin/folder", 0o755)
	os.MkdirAll(home+"/tools", 0o755)
	os.WriteFile(home+"/bin/run", []byte("#!/bin/sh\n"), 0o755)
	os.WriteFile(home+"/bin/data", nil, 0o644)
	os.WriteFile(home+"/here", []byte("#!/bin/sh\n"), 0o755)
	os.Symlink(home+"/bin/run", home+"/tools/linked")
	os.Symlink(home+"/bin/folder", home+"/tools/linked-folder")
	os.Symlink(home+"/bin/nothing", home+"/tools/dangling")
	a.open(1, home)
	m := a.reply(a.ask(1, `{"op":"names","dirs":["bin","","`+home+`/tools","/nonexistent"]}`))
	expect(t, *m.Names, []string{"here", "linked", "run"})
}

// MARK: Running programs

func TestOutputComesBeforeTheExitAndAllOfIt(t *testing.T) {
	// An app that is behind: it stops reading for a while after each megabyte, and once
	// more when the program has printed nearly everything and is about to end. Each stop
	// is longer than any grace a timer could give the output.
	const size = 3 << 20
	stops := []int{megabyte, 2 * megabyte, size - 512}
	read := 0
	a := startApp(t, func(last heard) {
		if last.kind == 'O' {
			read += len(last.payload)
		}
		if len(stops) > 0 && read >= stops[0] {
			stops = stops[1:]
			time.Sleep(400 * time.Millisecond)
		}
	})
	a.open(1, "/")
	id := a.ask(1, `{"op":"exec","cols":80,"rows":24,"argv":`+argv("/bin/sh", "-c", "head -c "+strconv.Itoa(size)+" /dev/zero | tr '\\0' x; echo; echo done")+`}`)
	frames := a.untilExit(1)
	var order []string
	for _, h := range frames {
		switch {
		case h.kind == 'O':
			order = append(order, "output")
		case h.message.Re != nil && *h.message.Re == id:
			order = append(order, "started")
		case h.message.Ev == "exit":
			order = append(order, "exit")
		}
	}
	// The answer first, the exit last, and between them everything the program printed.
	if order[0] != "started" || order[len(order)-1] != "exit" || len(order) < 3 {
		t.Errorf("out of order: %v … %v", order[:min(3, len(order))], order[max(0, len(order)-3):])
	}
	out := output(frames, 1)
	if len(out) != size+len("\r\ndone\r\n") || !strings.HasSuffix(out, "x\r\ndone\r\n") {
		t.Errorf("got %d bytes ending in %q, want %d ending in done", len(out), out[max(0, len(out)-12):], size+8)
	}
	expect(t, *frames[len(frames)-1].message.Code, 0)
	// Nothing of that program after its exit.
	id = a.ask(1, `{"op":"plan","text":"ls"}`)
	a.reply(id)
	for _, h := range a.held {
		if h.kind == 'O' {
			t.Errorf("output after the exit: %q", h.payload)
		}
	}
}

// A program that is given a tab of its own goes on there: what it prints, what is typed
// for it and its end are that tab's, and the tab it started in runs the next command.
func TestARunningProgramCanBeGivenATabOfItsOwn(t *testing.T) {
	a := startApp(t, nil)
	a.open(1, "/")
	// Nothing runs yet: there is nothing to move.
	expect(t, a.reply(a.ask(1, `{"op":"move","tab":7}`)).Result, "refused")
	a.reply(a.ask(1, `{"op":"exec","cols":80,"rows":24,"argv":`+argv("/bin/sh", "-c", "echo one; read x; echo got $x")+`}`))
	a.next("the program's first line", func(h heard) bool { return h.kind == 'O' && h.tab == 1 && strings.Contains(string(h.payload), "one") })
	// Not under a number a tab already has.
	expect(t, a.reply(a.ask(1, `{"op":"move","tab":1}`)).Result, "refused")
	expect(t, a.reply(a.ask(1, `{"op":"move","tab":7}`)).Result, "moved")
	// The first tab is free: it runs another program to its end while the first one waits.
	expect(t, a.reply(a.ask(1, `{"op":"exec","cols":80,"rows":24,"argv":`+argv("/bin/echo", "next")+`}`)).Result, "started")
	if out := output(a.untilExit(1), 1); !strings.Contains(out, "next") || strings.Contains(out, "got") {
		t.Errorf("the first tab printed %q", out)
	}
	// What is typed into the program's own tab reaches it, and its end is said there.
	a.frame('I', 7, []byte("yes\n"))
	frames := a.untilExit(7)
	if out := output(frames, 7); !strings.Contains(out, "got yes") {
		t.Errorf("the program's own tab printed %q", out)
	}
	if out := output(frames, 1); out != "" {
		t.Errorf("the first tab heard %q of a program that had left it", out)
	}
	expect(t, *frames[len(frames)-1].message.Code, 0)
}

// A program in a tab of its own can come back to a tab that is open, when nothing runs
// there: it is what that tab runs from then on.
func TestAProgramCanGoBackToATabThatRunsNothing(t *testing.T) {
	a := startApp(t, nil)
	a.open(1, "/")
	a.reply(a.ask(1, `{"op":"exec","cols":80,"rows":24,"argv":`+argv("/bin/sh", "-c", "echo one; read x; echo got $x")+`}`))
	a.next("the program's first line", func(h heard) bool { return h.kind == 'O' && h.tab == 1 && strings.Contains(string(h.payload), "one") })
	expect(t, a.reply(a.ask(1, `{"op":"move","tab":7}`)).Result, "moved")
	// Not while the tab runs something else.
	a.reply(a.ask(1, `{"op":"exec","cols":80,"rows":24,"argv":`+argv("/bin/sh", "-c", "read y")+`}`))
	expect(t, a.reply(a.ask(7, `{"op":"move","tab":1}`)).Result, "refused")
	a.frame('I', 1, []byte("\n"))
	a.untilExit(1)
	expect(t, a.reply(a.ask(7, `{"op":"move","tab":1}`)).Result, "moved")
	// The tab is taken: it runs nothing else meanwhile.
	expect(t, a.reply(a.ask(1, `{"op":"exec","cols":80,"rows":24,"argv":`+argv("/bin/echo", "no")+`}`)).Result, "refused")
	a.frame('I', 1, []byte("yes\n"))
	frames := a.untilExit(1)
	if out := output(frames, 1); !strings.Contains(out, "got yes") {
		t.Errorf("the tab the program came back to printed %q", out)
	}
	if out := output(frames, 7); out != "" {
		t.Errorf("the tab the program left heard %q", out)
	}
}

// A tab can be a connection to a port of the backend's machine: what the app sends
// reaches the port, what the port answers reaches the app, and each side hears when the
// other has no more to send.
func TestATabCanBeAConnectionToAPort(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	// What listens there answers in capitals once it has heard everything.
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		heard, _ := io.ReadAll(conn)
		conn.Write([]byte(strings.ToUpper(string(heard))))
	}()
	port := strconv.Itoa(listener.Addr().(*net.TCPAddr).Port)
	a := startApp(t, nil)
	expect(t, a.reply(a.ask(5, `{"op":"dial","host":"127.0.0.1","port":`+port+`}`)).Result, "connected")
	a.frame('I', 5, []byte("hello "))
	a.frame('I', 5, []byte("there"))
	took := int64(0)
	for took < 11 {
		took += *a.event(5, "took").Size
	}
	a.send(5, `{"op":"eof"}`)
	a.event(5, "eof")
	var answer []byte
	for _, h := range a.held {
		if h.kind == 'O' && h.tab == 5 {
			answer = append(answer, h.payload...)
		}
	}
	expect(t, string(answer), "HELLO THERE")
	a.reply(a.ask(5, `{"op":"close"}`))
	// Nothing listens on a port that was just let go of: the app is told why not.
	listener.Close()
	if m := a.reply(a.ask(6, `{"op":"dial","host":"127.0.0.1","port":`+port+`}`)); m.Result != "refused" || m.Note == nil {
		t.Errorf("a port nothing listens on: %+v", m)
	}
}

// Closing the tab a program was started in leaves the program that has a tab of its own
// alone; closing its own tab hangs up on it.
func TestAProgramInItsOwnTabEndsWithThatTab(t *testing.T) {
	a := startApp(t, nil)
	a.open(1, "/")
	a.reply(a.ask(1, `{"op":"exec","cols":80,"rows":24,"argv":`+argv("/bin/sh", "-c", "echo $$; exec sleep 300")+`}`))
	said := a.next("the program's number", func(h heard) bool { return h.kind == 'O' && h.tab == 1 })
	pid, err := strconv.Atoi(strings.TrimSpace(string(said.payload)))
	if err != nil {
		t.Fatalf("no number in %q", said.payload)
	}
	expect(t, a.reply(a.ask(1, `{"op":"move","tab":7}`)).Result, "moved")
	a.reply(a.ask(1, `{"op":"close"}`))
	a.reply(a.ask(7, `{"op":"plan","text":"ls"}`))
	if !alive(pid) {
		t.Fatalf("the program went with the tab it had left")
	}
	a.reply(a.ask(7, `{"op":"close"}`))
	eventually(t, "the program has ended", func() bool { return !alive(pid) })
}

// The case a timer loses: the program prints, the app is not reading, the program prints
// its last and ends. Those last words are in the terminal and nowhere else when the end
// is noticed (on Linux; macOS doesn't let a program go before its terminal has been
// read). They come before the exit however long the app took, also when a job the
// program left behind keeps the terminal open, so that it never says "that was all".
func TestWhatAProgramPrintedLastIsNotLost(t *testing.T) {
	var home string
	a := startApp(t, func(last heard) {
		if last.kind != 'J' || last.message.Result != "started" {
			return
		}
		// The app reads on only when the program has printed everything and, where that
		// can be before the app has read it, has ended and been noticed to have.
		for began := time.Now(); time.Since(began) < soon; time.Sleep(5 * time.Millisecond) {
			pid, err := os.ReadFile(home + "/printed")
			if number, _ := strconv.Atoi(strings.TrimSpace(string(pid))); err == nil && number > 0 && (runtime.GOOS != "linux" || !alive(number)) {
				return
			}
		}
	})
	home = os.Getenv("HOME")
	a.open(1, "/")
	for _, script := range []string{
		// (The pause only makes it likelier that the first words are on their way to the
		// app, alone, when the last are printed.)
		"printf first; sleep 0.2; printf ' and last'; echo $$ > ~/printed; exit 5",
		"trap '' HUP; (while [ ! -e ~/release ]; do sleep 0.1; done) & printf first; sleep 0.2; printf ' and last'; echo $$ > ~/printed; exit 5",
	} {
		os.Remove(home + "/printed")
		a.ask(1, `{"op":"exec","cols":80,"rows":24,"argv":`+argv("/bin/sh", "-c", script)+`}`)
		frames := a.untilExit(1)
		expect(t, []any{script, output(frames, 1), *frames[len(frames)-1].message.Code}, []any{script, "first and last", 5})
	}
	os.WriteFile(home+"/release", nil, 0o644)
}

func TestAJobLeftBehindDoesNotHoldTheExit(t *testing.T) {
	a := startApp(t, nil)
	home := os.Getenv("HOME")
	a.open(1, "/")
	run := func(script string) string {
		t.Helper()
		id := a.ask(1, `{"op":"exec","cols":80,"rows":24,"argv":`+argv("/bin/sh", "-c", script)+`}`)
		expect(t, a.reply(id).Result, "started")
		return output(a.untilExit(1), 1)
	}
	// The jobs go on until they are released, which is after everything below has been
	// seen to happen without waiting for them. (They ignore the hang-up that Linux sends
	// a job when its shell ends, from before they start, so it can't come too early for
	// them; macOS takes the terminal away from them instead.)
	t.Cleanup(func() { os.WriteFile(home+"/release", nil, 0o644) })
	held := func() {
		t.Helper()
		if exists(home + "/release") {
			t.Fatal("the jobs were released too early")
		}
	}
	// The shell ends at once; the job it started keeps the terminal open.
	expect(t, run("trap '' HUP; (while [ ! -e ~/release ]; do sleep 0.1; done; echo late; : > ~/job-over) & echo first"), "first\r\n")
	held()
	// The tab is free again while the job still runs.
	expect(t, run("echo second"), "second\r\n")
	held()
	// A job that prints without a pause can't hold the exit either: reading "what is
	// there now" alone would not come to an end with it.
	if out := run("trap '' HUP; (while [ ! -e ~/release ]; do echo spam; done) & echo first"); !strings.Contains("\r\n"+out, "\r\nfirst\r\n") {
		t.Errorf("got %d bytes without the shell's own word", len(out))
	}
	held()
	// What a job prints after its shell's exit is nobody's.
	os.WriteFile(home+"/release", nil, 0o644)
	eventually(t, "the job's end", func() bool { return exists(home + "/job-over") })
	expect(t, run("echo third"), "third\r\n")
	for _, h := range a.held {
		if h.kind == 'O' {
			t.Errorf("output that belongs to no command: %q", h.payload)
		}
	}
}

// Closing a tab takes its program's terminal away at once and ends the program, also
// one that reads nothing and has been typed far ahead of. The other tabs go on, and
// nothing more is said about the closed ones.
func TestClosingATabHangsUpOnItsProgram(t *testing.T) {
	a := startApp(t, nil)
	home := os.Getenv("HOME")
	a.open(1, "/")
	a.open(2, "/")
	a.open(3, "/")
	start := func(tab uint32, script string) int {
		t.Helper()
		id := a.ask(tab, `{"op":"exec","cols":80,"rows":24,"argv":`+argv("/bin/sh", "-c", script)+`}`)
		expect(t, a.reply(id).Result, "started")
		line := string(a.next("the program's number", func(h heard) bool { return h.kind == 'O' && h.tab == tab }).payload)
		pid, _ := strconv.Atoi(strings.TrimSpace(line))
		if pid == 0 || !alive(pid) {
			t.Fatalf("no program to close the tab on (%q)", line)
		}
		// More typing than a terminal holds for a program that takes none of it.
		a.frame('I', tab, bytes.Repeat([]byte("a line nobody reads\n"), 8<<10))
		return pid
	}
	// One program takes the hang-up as its cue to leave, and has something to say on the
	// way out, which nobody will read. One shrugs it off, and notices by itself when
	// printing stops working.
	polite := start(1, "trap ': > ~/hung-up; echo shutting down; exit 0' HUP; echo $$; while :; do sleep 0.1; done")
	stubborn := start(3, "trap '' HUP; echo $$; while :; do sleep 0.1; /bin/echo tick || : > ~/terminal-gone; done")
	a.send(1, `{"op":"close"}`)
	a.send(3, `{"op":"close"}`)
	eventually(t, "the hang-up", func() bool { return exists(home + "/hung-up") })
	eventually(t, "the end of the program that took the hint", func() bool { return !alive(polite) })
	// The terminal went with the tab, not with the program: it was still running to see it.
	eventually(t, "the terminal's going", func() bool { return exists(home + "/terminal-gone") })
	eventually(t, "the end of the program that didn't", func() bool { return !alive(stubborn) })

	id := a.ask(2, `{"op":"exec","cols":80,"rows":24,"argv":`+argv("/bin/echo", "still here")+`}`)
	expect(t, a.reply(id).Result, "started")
	expect(t, output(a.untilExit(2), 2), "still here\r\n")
	for _, h := range a.held {
		if h.tab != 2 && (h.message.Ev == "exit" || h.kind == 'O') {
			t.Errorf("a closed tab still spoke: %q", h.payload)
		}
	}
}

// What a shell line prints for these tests: where the bridge keeps its state (the
// bridge's own variable) and who the shell is, then, ignoring every hang-up, more and
// more, noting when that stops working.
const stubbornLine = `trap '' HUP; echo $__swiftty_d $$; while :; do /bin/echo spam || : > ~/terminal-gone; done`

// startStubborn runs stubbornLine in a tab and returns the state folder and the shell.
func (a *app) startStubborn() (state string, pid int) {
	a.t.Helper()
	a.open(1, "/")
	request, _ := json.Marshal(map[string]any{"op": "run", "shell": true, "cols": 80, "rows": 24, "text": stubbornLine})
	m := a.reply(a.ask(1, string(request)))
	expect(a.t, []any{m.Result, m.ViaShell}, []any{"started", true})
	fields := strings.Fields(string(a.next("the shell's words", func(h heard) bool { return h.kind == 'O' }).payload))
	if len(fields) < 2 {
		a.t.Fatalf("got %q", fields)
	}
	state = fields[0]
	pid, _ = strconv.Atoi(fields[1])
	if !exists(state+"/aliases") || !alive(pid) {
		a.t.Fatalf("the shell isn't running as expected (%q)", fields[:2])
	}
	return state, pid
}

// nothingLeft checks what must be so once a backend has left: the program is gone, it
// saw its terminal go while it still ran, and the state folder is cleared.
func nothingLeft(t *testing.T, state string, pid int) {
	t.Helper()
	if alive(pid) {
		t.Errorf("the shell outlived the backend")
	}
	if !exists(os.Getenv("HOME") + "/terminal-gone") {
		t.Errorf("the program never saw its terminal go")
	}
	if exists(state) {
		t.Errorf("the state folder was left behind")
	}
}

// A program that ignores the hang-up is killed after the grace it was given, and the
// backend doesn't leave before what the program left behind is cleared.
func TestTheBackendLeavesNothingBehind(t *testing.T) {
	a := startApp(t, nil)
	state, pid := a.startStubborn()
	began := time.Now()
	a.to.Close() // the app is gone
	select {
	case err := <-a.served:
		expect(t, err, nil)
	case <-time.After(3 * soon):
		t.Fatal("the backend didn't leave")
	}
	if took := time.Since(began); took < hangUpGrace {
		t.Errorf("the backend left after %v; the program had %v to end by itself", took, hangUpGrace)
	}
	nothingLeft(t, state, pid)
}

// The same for a backend that is a process of its own, in the ways an app goes: its end
// of both streams closing at once (it quit, it crashed, an ssh connection dropped) while
// a program is printing, and its telling the backend to go.
func TestABackendProcessEndsInOrder(t *testing.T) {
	ended := func(a *app) *os.ProcessState {
		t.Helper()
		done := make(chan struct{})
		go func() {
			a.process.Wait()
			close(done)
		}()
		select {
		case <-done:
		case <-time.After(3 * soon):
			t.Fatal("the backend didn't leave")
		}
		return a.process.ProcessState
	}
	t.Run("programs get their signals as usual", func(t *testing.T) {
		// What the backend does about signals for itself must not come down to the programs
		// it starts: a program that a closed pipe is meant to end still ends by it.
		a, _ := startProcess(t)
		a.open(1, "/")
		for name, number := range map[string]syscall.Signal{"PIPE": syscall.SIGPIPE, "TERM": syscall.SIGTERM, "HUP": syscall.SIGHUP} {
			m := a.reply(a.ask(1, `{"op":"capture","argv":`+argv("sh", "-c", "kill -"+name+" $$; echo survived")+`}`))
			expect(t, []any{name, *m.Out, *m.Code}, []any{name, "", -1})
			id := a.ask(1, `{"op":"exec","cols":80,"rows":24,"argv":`+argv("/bin/sh", "-c", "kill -"+name+" $$; echo survived")+`}`)
			expect(t, a.reply(id).Result, "started")
			frames := a.untilExit(1)
			expect(t, []any{name, output(frames, 1), *frames[len(frames)-1].message.Code}, []any{name, "", 128 + int(number)})
		}
	})
	t.Run("the streams close", func(t *testing.T) {
		a, closeOutput := startProcess(t)
		state, pid := a.startStubborn()
		closeOutput()
		a.to.Close()
		// It left by itself (a signal for the closed stream didn't take it), having said why
		// if it was the writing that told it.
		how := ended(a)
		if !how.Exited() || how.ExitCode() > 1 || (how.ExitCode() == 1 && !strings.Contains(a.said.String(), "the stream to the app broke")) {
			t.Errorf("the backend ended with %v, saying %q", how, a.said.String())
		}
		nothingLeft(t, state, pid)
	})
	for _, sig := range []syscall.Signal{syscall.SIGTERM, syscall.SIGHUP} {
		t.Run("told to go by "+sig.String(), func(t *testing.T) {
			a, _ := startProcess(t)
			state, pid := a.startStubborn()
			a.process.Process.Signal(sig)
			if how := ended(a); !how.Exited() || how.ExitCode() != 0 {
				t.Errorf("the backend ended with %v, saying %q", how, a.said.String())
			}
			nothingLeft(t, state, pid)
		})
	}
}

func TestAProgramThatIsNotReadingCanOnlyBeTypedSoFarAheadOf(t *testing.T) {
	// A terminal nobody reads from: what is written to it waits.
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	defer writer.Close()
	stopped, stop, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer stopped.Close()
	k := newKeys(writer, stopped)
	state := func() (held int, done bool) {
		k.mu.Lock()
		defer k.mu.Unlock()
		return k.held, k.done
	}
	// typedAhead may wait, counting what the terminal has taken only part of, and not a
	// byte more.
	chunk := make([]byte, typedAhead/4)
	for i := 0; i < 4; i++ {
		expect(t, k.put(chunk), true)
	}
	expect(t, []any{k.put(chunk), k.put(make([]byte, 128<<10))}, []any{false, false})
	// The terminal takes what it has room for and no more: the rest goes on waiting.
	eventually(t, "the first of it to be written", func() bool { held, _ := state(); return held < typedAhead })
	read := make([]byte, 1<<10)
	if n, err := reader.Read(read); err != nil || n == 0 {
		t.Fatalf("nothing arrived: %v", err)
	}
	held, done := state()
	if held <= typedAhead-megabyte || held >= typedAhead || done {
		t.Errorf("%d bytes wait (done: %v) of %d typed into a terminal nobody reads", held, done, typedAhead)
	}

	// The program ends, or its tab closes: whoever feeds the terminal is not kept by a
	// terminal that takes nothing, and nothing is held for it any more.
	stop.Close()
	eventually(t, "the end of the queue", func() bool { _, done := state(); return done })
	held, _ = state()
	expect(t, []any{held, len(k.waiting), k.put(chunk)}, []any{0, 0, true})
}

func TestTypingTooFarAheadRingsTheBell(t *testing.T) {
	var out bytes.Buffer
	full := &keys{held: typedAhead}
	full.more = sync.NewCond(&full.mu)
	b := &backend{wire: newWire(&out), tab: 3, current: &running{keys: full}}
	b.typed([]byte("x"))
	// One frame of output for the tab: the bell.
	expect(t, out.String(), "O\x00\x00\x00\x03\x00\x00\x00\x01\a")
	out.Reset()
	full.held = 0
	b.typed([]byte("x"))
	expect(t, []any{out.Len(), full.held}, []any{0, 1})
}

func TestOnlyWhatCanBeWatchedIsWaitedOn(t *testing.T) {
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	ready, err := readable(false, reader)
	expect(t, []any{ready, err}, []any{[]bool{false}, nil})
	writer.Write([]byte("x"))
	ready, err = readable(true, reader, reader)
	expect(t, []any{ready, err}, []any{[]bool{true, true}, nil})
	reader.Read(make([]byte, 1))
	// The other end closing is something to read too: that it closed.
	woken := make(chan []bool)
	go func() {
		ready, _ := readable(true, reader)
		woken <- ready
	}()
	writer.Close()
	select {
	case ready := <-woken:
		expect(t, ready, []bool{true})
	case <-time.After(soon):
		t.Fatal("a closed pipe didn't wake its reader")
	}
	// A descriptor select has no place for is refused, not misread; so is a closed file.
	_, _, err = selectReady([]int{fdSetSize}, nil, false)
	expect(t, err, errUnwatchable)
	_, _, err = selectReady(nil, []int{fdSetSize}, false)
	expect(t, err, errUnwatchable)
	_, err = readable(false, writer)
	expect(t, err, os.ErrClosed)
	expect(t, setSize(writer, winsize{}), os.ErrClosed)
}

func TestCaptureKeepsNoMoreThanAskedFor(t *testing.T) {
	a := startApp(t, nil)
	a.open(1, "/")
	capture := func(limit int, script string) message {
		return a.reply(a.ask(1, `{"op":"capture","limit":`+strconv.Itoa(limit)+`,"argv":`+argv("sh", "-c", script)+`}`))
	}
	// The first of the output, and how the program itself ended: it wasn't cut short.
	m := capture(10, "head -c 3000000 /dev/zero | tr '\\0' x; exit 3")
	expect(t, []any{*m.Out, *m.Code}, []any{"xxxxxxxxxx", 3})
	// More than the most is the most, not the usual.
	m = capture(100*megabyte, "head -c 5000000 /dev/zero | tr '\\0' x")
	expect(t, []any{len(*m.Out), *m.Code}, []any{captureAtMost, 0})
	m = capture(0, "head -c 2000000 /dev/zero | tr '\\0' x")
	expect(t, []any{len(*m.Out), *m.Code}, []any{captureUsual, 0})
	m = capture(0, "printf hi")
	expect(t, []any{*m.Out, *m.Code}, []any{"hi", 0})

	kept := &firstOf{limit: 5}
	for _, piece := range []string{"ab", "cde", "fgh", "i"} {
		n, err := kept.Write([]byte(piece))
		expect(t, []any{n, err}, []any{len(piece), nil})
	}
	expect(t, string(kept.kept), "abcde")
}
