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
//
// What the app sends is held to this:
//
//   - A frame is 'J' or 'I' and no longer than maxFrame. Anything else means the two ends
//     no longer agree on where frames start, and nothing after it can be trusted: the
//     backend says so on its error output, ends what runs in every tab and exits.
//   - Every request with an "id" is answered, also one that can't be carried out: an
//     operation this backend doesn't know, a tab that isn't open, a message that can't be
//     read but whose id can. Such an answer is {"result": "refused", "note": why}.
//   - A request without an "id" asks for no answer. One for a tab that isn't open is
//     dropped (the tab may just have closed, like typing that arrives for it); one that
//     fails otherwise is reported on the error output.
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"os/signal"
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

const megabyte = 1 << 20

const (
	// The longest frame the app may send. Its longest are a file's text being saved and
	// a paste; a length past this is not a length but a stream gone wrong.
	maxFrame = 64 * megabyte
	// The most that waits to be typed into a program, counted to the byte its terminal
	// has yet to take. What is typed when it would come to more is dropped (see typed).
	// A paste arrives faster than a terminal takes it, so this is also the largest paste
	// that goes through whole: the largest frame, into a program nothing else waits for.
	typedAhead = 64 * megabyte
	// How much is read at a time: from the app, and from a terminal.
	ioChunk = 64 << 10
	// The largest file whose text is handed over in one message: the editor takes no
	// larger one, and the viewer fetches larger ones itself (see bytes).
	textAtOnce = 4 * megabyte
	// The longest stretch of a file that bytes answers at once.
	pieceAtMost = megabyte
	// How much of a text file read answers.
	readAtMost = megabyte
	// How much of a program's output capture keeps: when the request doesn't say, and at most.
	captureUsual  = megabyte
	captureAtMost = 4 * megabyte
	// More than a terminal holds of what a program printed and nobody has read yet (some
	// tens of kilobytes on Linux, less on macOS).
	terminalHolds = megabyte
)

const (
	// How long a program has to end after its tab closed (SIGHUP) before it is killed.
	hangUpGrace = 1500 * time.Millisecond
	// How long the backend stays for the programs it killed on its way out. SIGKILL can't
	// be refused, but a process stuck in the kernel takes its time: the backend doesn't.
	//
	// The two together are the longest the backend takes to leave once it is told to.
	// The app must be more patient than that before it makes the backend go (it gives 3 s
	// from closing the stream), or the backend can't finish clearing up.
	killGrace = time.Second
	// How long a program run by capture gets.
	capturePatience = 10 * time.Second
)

type request struct {
	Op     string   `json:"op"`
	ID     *int     `json:"id"` // nil when the app asks for no answer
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
	Tab    uint32   `json:"tab"` // move: the number of the tab the running program goes to
	Host   string   `json:"host"`
	Port   int      `json:"port"`
	Local  bool     `json:"local"` // init: the tab is on the machine the app runs on
	// run: the line's command is the program of that name, though the name means
	// something of the app's own first.
	Program bool `json:"program"`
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
	// With the result "exit": the backend is to be removed from the machine as the tab closes.
	RemoveBackend bool `json:"removeBackend,omitempty"`
}

// refused is the answer to a request that wasn't carried out, with why.
func refused(why string) message {
	return message{Result: "refused", Note: &note{Kind: "error", Text: why, Error: true}}
}

// MARK: A running program

// running is a program on its terminal, from its start until the app has been told
// that it ended.
type running struct {
	cmd      *exec.Cmd
	master   *os.File
	keys     *keys
	viaShell bool
	stateDir string

	// The tab the program runs in. It changes once at most: when the program is given a
	// tab of its own (see link.move). What the program prints is sent under own, so each
	// stretch of it goes to the tab that has the program at that moment, whole.
	own sync.Mutex
	tab *backend

	// The two things that end a program's time in its tab. Whoever follows its output
	// (see follow) waits on the terminal, which says nothing of either: the first of the
	// two closes roused's other end, and that makes it look up.
	exited chan struct{} // closed when the program has ended; code says how
	code   int
	hungUp chan struct{} // closed when the tab was closed under it
	roused *os.File
	rouse  func()

	mu     sync.Mutex  // guards the two below
	ended  bool        // the program has ended: nothing is left to kill
	killer *time.Timer // kills it when it outlives a hang-up
}

var signals = map[string]syscall.Signal{"INT": syscall.SIGINT, "TERM": syscall.SIGTERM, "KILL": syscall.SIGKILL, "HUP": syscall.SIGHUP}

// signal reaches the running program from outside, whatever it does with its keys:
// SIGINT (as ⌃C would), SIGTERM (asks it to end), SIGKILL (ends it, no questions).
// It goes to the process group the program leads, and to the group that holds the
// terminal when that is another one (a shell puts a job in a group of its own). A
// process that left both is not reached.
func (r *running) signal(sig syscall.Signal) error {
	// The program's number names its group only until the program has been collected.
	// Go's own record of the process says whether it has, as closely as can be said (see
	// os.Process: where the system can't wait for a process without collecting it, as on
	// macOS, nothing in a program can say it exactly).
	if errors.Is(r.cmd.Process.Signal(syscall.Signal(0)), os.ErrProcessDone) {
		return nil
	}
	leader := r.cmd.Process.Pid
	err := groupSignal(leader, sig)
	if group := foregroundGroup(r.master); group > 0 && group != leader {
		if other := groupSignal(group, sig); err == nil {
			err = other
		}
	}
	if err == syscall.EPERM {
		// macOS says this, too, of a group in which everyone is on the way out: when the
		// program has ended by now, that is what it was.
		select {
		case <-r.exited:
			return nil
		default:
		}
	}
	return err
}

// groupSignal signals a process group. A group with nobody left in it is no error.
func groupSignal(group int, sig syscall.Signal) error {
	if err := syscall.Kill(-group, sig); err != nil && err != syscall.ESRCH {
		return err
	}
	return nil
}

// print sends what the program printed to the tab it runs in.
func (r *running) print(output []byte) {
	r.own.Lock()
	defer r.own.Unlock()
	r.tab.frame('O', output)
}

// held locks the tab the program runs in, and returns it. (The tab can change while its
// lock is waited for: then the lock that was got is the wrong one, and the tab is asked
// for again. Whoever moves the program holds the lock of the tab it moves from.)
func (r *running) held() *backend {
	for {
		r.own.Lock()
		b := r.tab
		r.own.Unlock()
		b.mu.Lock()
		r.own.Lock()
		still := r.tab == b
		r.own.Unlock()
		if still {
			return b
		}
		b.mu.Unlock()
	}
}

// hangUp ends the program as closing a terminal window does: its terminal goes (see
// follow), what was typed for it and not yet taken is dropped, and it is sent SIGHUP.
// One that doesn't take the hint is killed after hangUpGrace. Whether it ends, and when,
// is still wait's to find out and follow's to act on: this only sees that it does.
func (r *running) hangUp() {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.ended || r.killer != nil {
		return
	}
	// The signal first, while the terminal can still say which group holds it.
	if err := r.signal(syscall.SIGHUP); err != nil {
		complain("couldn't hang up on " + r.cmd.Path + ": " + err.Error())
	}
	close(r.hungUp)
	r.rouse()
	r.keys.end()
	r.killer = time.AfterFunc(hangUpGrace, func() {
		if err := r.signal(syscall.SIGKILL); err != nil {
			complain("couldn't kill " + r.cmd.Path + ": " + err.Error())
		}
	})
}

// wait waits for the program to end and says so.
func (r *running) wait() {
	r.code = exitCode(r.cmd.Wait())
	r.mu.Lock()
	r.ended = true
	if r.killer != nil {
		r.killer.Stop()
	}
	r.mu.Unlock()
	close(r.exited)
	r.rouse()
}

// exitCode is how a program ended, as a shell counts it: its own code, 128 plus the
// signal that ended it, or -1 when that can't be known.
func exitCode(err error) int {
	if err == nil {
		return 0
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		if status, ok := exit.Sys().(syscall.WaitStatus); ok && status.Signaled() {
			return 128 + int(status.Signal())
		}
		return exit.ExitCode()
	}
	return -1
}

// keys holds what was typed for a program until the program's terminal takes it. A
// program that doesn't read must not hold up the other tabs: their typing comes down the
// same stream.
type keys struct {
	mu      sync.Mutex
	more    *sync.Cond
	waiting [][]byte
	held    int // how many bytes the terminal has yet to take, of what waits and of what is being written
	done    bool
}

// newKeys starts feeding a terminal what is typed for it, until end is called or stop
// can be read (the program ended, or its tab closed: see running.roused).
func newKeys(to, stop *os.File) *keys {
	k := &keys{}
	k.more = sync.NewCond(&k.mu)
	go k.feed(to, stop)
	return k
}

// feed writes what waits into the terminal, as much at a time as the terminal takes. It
// never waits inside a write: when the terminal is full it waits for room or for stop,
// whichever comes first, so a program that reads nothing can't keep it (or the terminal,
// see follow) past the program's end or the tab's.
func (k *keys) feed(to, stop *os.File) {
	defer k.end()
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
		for len(data) > 0 {
			n, err := writeNow(to, data)
			if err != nil {
				return // the terminal is gone: nothing more can be typed into it
			}
			data = data[n:]
			k.mu.Lock()
			if !k.done {
				k.held -= n
			}
			k.mu.Unlock()
			if n == 0 {
				stopped, _, err := ready(true, []*os.File{stop}, []*os.File{to})
				if err != nil || stopped[0] {
					return
				}
			}
		}
	}
}

// put takes what was typed. False when it can't be held: the program has left
// typedAhead untaken already.
func (k *keys) put(data []byte) bool {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.done {
		return true // typed after the program's end: there is nobody to type to
	}
	if k.held+len(data) > typedAhead {
		return false
	}
	k.waiting = append(k.waiting, data)
	k.held += len(data)
	k.more.Signal()
	return true
}

// end drops what waits and takes nothing more.
func (k *keys) end() {
	k.mu.Lock()
	k.done, k.waiting, k.held = true, nil, 0
	k.mu.Unlock()
	k.more.Signal()
}

// MARK: The stream

// wire is the one stream to the app, which every tab writes its frames to.
type wire struct {
	out   io.Writer
	broke chan struct{} // closed when a write failed: the app hears nothing more

	lock   sync.Mutex
	failed error // why it broke
}

func newWire(out io.Writer) *wire { return &wire{out: out, broke: make(chan struct{})} }

func (w *wire) frame(kind byte, tab uint32, payload []byte) {
	w.lock.Lock()
	defer w.lock.Unlock()
	if w.failed != nil {
		return
	}
	header := [9]byte{kind}
	binary.BigEndian.PutUint32(header[1:], tab)
	binary.BigEndian.PutUint32(header[5:], uint32(len(payload)))
	_, err := w.out.Write(header[:])
	if err == nil {
		_, err = w.out.Write(payload)
	}
	if err != nil {
		// Part of a frame may have gone out: whatever followed would be read as its rest.
		// Nothing more is written, and whoever serves the app hears of it (see serve).
		w.failed = err
		close(w.broke)
	}
}

// failure is why the stream broke, once it has.
func (w *wire) failure() error {
	w.lock.Lock()
	defer w.lock.Unlock()
	return w.failed
}

func (w *wire) send(tab uint32, m message) {
	data, err := json.Marshal(m)
	if err != nil {
		complain("a message couldn't be written down: " + err.Error())
		return
	}
	w.frame('J', tab, data)
}

// errFrame is a frame the app can't have meant.
type errFrame string

func (e errFrame) Error() string { return string(e) }

// readFrame reads the app's next frame. io.EOF (or io.ErrUnexpectedEOF, in the middle
// of one) when the app's side of the stream has closed; an errFrame for a frame that
// isn't one.
func readFrame(in io.Reader) (kind byte, tab uint32, payload []byte, err error) {
	var header [9]byte
	if _, err = io.ReadFull(in, header[:]); err != nil {
		return 0, 0, nil, err
	}
	kind, tab = header[0], binary.BigEndian.Uint32(header[1:])
	length := binary.BigEndian.Uint32(header[5:])
	if kind != 'J' && kind != 'I' {
		return 0, 0, nil, errFrame("the app sent a frame of a kind that doesn't exist (" + strconv.Quote(string(rune(kind))) + ")")
	}
	if length > maxFrame {
		return 0, 0, nil, errFrame("the app sent a frame of " + strconv.FormatUint(uint64(length), 10) + " bytes; the longest is " + strconv.Itoa(maxFrame))
	}
	payload = make([]byte, length)
	if _, err = io.ReadFull(in, payload); err != nil {
		return 0, 0, nil, err
	}
	return kind, tab, payload, nil
}

// link is the backend's end of the stream: the tabs it serves, by the numbers the app
// gave them.
type link struct {
	wire   *wire
	bridge bridge
	tabs   map[uint32]*backend
	// The programs that run, each until what it leaves behind has been cleared (see finish).
	programs sync.WaitGroup
}

// serve carries out what the app sends until there is no more to serve: the app's side
// of the stream closed, the backend was told to go (a signal), or the stream broke. Then
// it ends what runs in every tab. An error is returned when it stopped because something
// is wrong: a frame that isn't one, or a stream that can't be read or written.
func (l *link) serve(in io.Reader, told <-chan os.Signal) error {
	type frame struct {
		kind    byte
		tab     uint32
		payload []byte
	}
	// The app's frames are read apart from carrying them out, so that reading them is not
	// the only thing serve can wait for.
	frames, readEnded, over := make(chan frame), make(chan error, 1), make(chan struct{})
	defer close(over)
	go func() {
		reader := bufio.NewReaderSize(in, ioChunk)
		for {
			kind, tab, payload, err := readFrame(reader)
			if err != nil {
				readEnded <- err
				return
			}
			select {
			case frames <- frame{kind, tab, payload}:
			case <-over:
				return
			}
		}
	}()
	var failed error
	for serving := true; serving; {
		select {
		case f := <-frames:
			l.take(f.kind, f.tab, f.payload)
		case err := <-readEnded:
			if err != io.EOF && err != io.ErrUnexpectedEOF {
				failed = err
			}
			serving = false
		case <-told:
			serving = false
		case <-l.wire.broke:
			failed = errors.New("the stream to the app broke: " + l.wire.failure().Error())
			serving = false
		}
	}
	l.close()
	return failed
}

func (l *link) take(kind byte, number uint32, payload []byte) {
	b := l.tabs[number]
	if kind == 'I' {
		if b != nil {
			b.typed(payload)
		}
		return
	}
	var r request
	if err := json.Unmarshal(payload, &r); err != nil {
		l.unreadable(number, payload, err)
		return
	}
	switch {
	case b == nil && r.Op == "init":
		b = &backend{wire: l.wire, tab: number, bridge: l.bridge, programs: &l.programs}
		b.shell = Shell{Env: map[string]string{}, Aliases: map[string]string{}, Chosen: map[string]string{}}
		l.tabs[number] = b
		b.handle(r)
	case b == nil && r.Op == "dial":
		// A tab that is a connection to a port, from this machine (see stream).
		b = &backend{wire: l.wire, tab: number, bridge: l.bridge, programs: &l.programs}
		b.shell = Shell{Env: map[string]string{}, Aliases: map[string]string{}, Chosen: map[string]string{}}
		l.tabs[number] = b
		go b.dial(r)
	case b == nil:
		if r.ID != nil {
			m := refused("This tab isn't open")
			m.Re = r.ID
			l.wire.send(number, m)
		}
	case r.Op == "move":
		l.move(b, r)
	case r.Op == "close":
		b.reply(r.ID, message{Result: "done"})
		b.hangUp()
		delete(l.tabs, number)
	default:
		b.handle(r)
	}
}

// move takes the program running in a tab to another tab, by the number the app names:
// a new tab that is only there for the program (it has no folder or variables to speak
// of, and goes when the app closes it), or a tab that is open and runs nothing, where the
// program then is what that tab runs. From the answer on, what the program prints, what
// is typed for it and its end are the other tab's, and the tab it left is free.
func (l *link) move(b *backend, r request) {
	b.mu.Lock()
	defer b.mu.Unlock()
	run := b.current
	if run == nil {
		b.reply(r.ID, refused(errIdle.Error()))
		return
	}
	if r.Tab == 0 || r.Tab == b.tab {
		b.reply(r.ID, refused("The program needs another tab to go to"))
		return
	}
	to := l.tabs[r.Tab]
	if to == nil {
		to = &backend{wire: l.wire, tab: r.Tab, bridge: b.bridge, programs: b.programs, lang: b.lang}
		to.shell = Shell{Cwd: b.shell.Cwd, Env: map[string]string{}, Aliases: map[string]string{}, Chosen: map[string]string{}}
		l.tabs[r.Tab] = to
	}
	// (Two tabs' locks at once, here only: requests are carried out one at a time, and
	// nothing else that holds a tab's lock asks for another's.)
	to.mu.Lock()
	defer to.mu.Unlock()
	if to.current != nil {
		b.reply(r.ID, refused("A program is running there"))
		return
	}
	// Under the program's own lock, with the answer: nothing it prints can come between
	// the answer and the change of tab.
	run.own.Lock()
	run.tab = to
	to.current = run
	b.current = nil
	b.reply(r.ID, message{Result: "moved"})
	run.own.Unlock()
}

// unreadable deals with a message that isn't a request: a value of the wrong kind, or
// no JSON at all. When its id can still be read, whoever sent it is told.
func (l *link) unreadable(number uint32, payload []byte, problem error) {
	var only struct {
		ID *int `json:"id"`
	}
	if json.Unmarshal(payload, &only) == nil && only.ID != nil {
		m := refused("Swiftty's backend couldn't read the request: " + problem.Error())
		m.Re = only.ID
		l.wire.send(number, m)
		return
	}
	complain("the app sent a message that can't be read: " + problem.Error())
}

// close ends what runs in every tab, and stays until each program has ended and what it
// left behind is cleared. hangUp sees to it that they end; killGrace is for the one that
// even SIGKILL doesn't end in time.
func (l *link) close() {
	for _, b := range l.tabs {
		b.hangUp()
	}
	cleared := make(chan struct{})
	go func() {
		l.programs.Wait()
		close(cleared)
	}()
	late := time.NewTimer(hangUpGrace + killGrace)
	defer late.Stop()
	select {
	case <-cleared:
	case <-late.C:
		complain("a program didn't end in time; leaving without it")
	}
}

func main() {
	if len(os.Args) > 1 && os.Args[1] == "--version" {
		os.Stdout.WriteString(Version + "\n")
		return
	}
	// An app that is gone must not take the backend with it on the spot, as a write to a
	// closed stream otherwise does (SIGPIPE): with the signal asked for, the write fails
	// instead, and serve ends what runs and clears up. The signal itself says nothing the
	// failed write doesn't, so nobody listens for it. (Asked for, not ignored: a signal
	// that is ignored stays ignored in every program the backend starts.)
	signal.Notify(make(chan os.Signal, 1), syscall.SIGPIPE)
	// Being told to go (the app's SIGTERM when it has waited long enough, a SIGHUP when an
	// ssh connection drops) ends the same orderly way.
	told := make(chan os.Signal, 1)
	signal.Notify(told, syscall.SIGTERM, syscall.SIGHUP)

	l := &link{wire: newWire(os.Stdout), bridge: findBridge(ownEnvironment()), tabs: map[uint32]*backend{}}
	if _, err := os.Stdout.WriteString(Magic); err != nil {
		complain("the stream to the app broke: " + err.Error())
		os.Exit(1)
	}
	if err := l.serve(os.Stdin, told); err != nil {
		complain(err.Error())
		os.Exit(1)
	}
}

// MARK: A tab

// backend is one tab: its folder and variables, and the program running in it.
type backend struct {
	lang     string // the app's locale, for a machine that sets none
	wire     *wire
	tab      uint32
	programs *sync.WaitGroup
	gone     atomic.Bool // the app closed the tab: nothing more is said about it

	mu      sync.Mutex // guards everything below
	shell   Shell
	bridge  bridge
	current *running
	stream  *stream // the connection the tab is, when it is one (see dial)
}

func (b *backend) frame(kind byte, payload []byte) {
	if !b.gone.Load() {
		b.wire.frame(kind, b.tab, payload)
	}
}

// typed hands what the user typed to the running program.
func (b *backend) typed(data []byte) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.stream != nil {
		b.stream.put(data)
		return
	}
	if b.current != nil && !b.current.keys.put(data) {
		// The program isn't reading and has been typed far ahead of. What a terminal does
		// when its own queue for typing is full: drop it and ring the bell. (Under mu, so
		// the bell can't come after the program's exit.)
		b.frame('O', []byte{'\a'})
	}
}

// hangUp ends what runs in the tab, as closing a terminal window does.
func (b *backend) hangUp() {
	b.gone.Store(true)
	b.mu.Lock()
	if b.current != nil {
		b.current.hangUp()
	}
	if b.stream != nil {
		b.stream.close()
	}
	b.mu.Unlock()
}

func (b *backend) send(m message) {
	if !b.gone.Load() {
		b.wire.send(b.tab, m)
	}
}

// reply answers a request, when it asked for an answer.
func (b *backend) reply(id *int, m message) {
	if id != nil {
		m.Re = id
		b.send(m)
	}
}

// errIdle is why a request about the running program can't be carried out when there is none.
var errIdle = errors.New("Nothing is running")

// settle ends a request that wants nothing back but to hear that it was done. With an
// id it is answered either way. Without one nobody is waiting: what went wrong goes to
// the error output, unless it is only that the program has just ended, which the app
// can't have known when it asked.
func (b *backend) settle(r request, err error) {
	switch {
	case err == nil:
		b.reply(r.ID, message{Result: "done"})
	case r.ID != nil:
		b.reply(r.ID, refused(err.Error()))
	case err != errIdle:
		complain(r.Op + ": " + err.Error())
	}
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

// said is a problem the tab has to tell the app about unasked.
func (b *backend) said(kind, problem string) {
	b.send(message{Ev: "note", Note: &note{Kind: kind, Text: problem, Error: true}})
}

func (b *backend) handle(r request) {
	switch r.Op {
	case "init":
		b.start(r)
		b.reply(r.ID, message{Result: "done"})
	case "eof", "took":
		// About the connection the tab is: the app has no more to send, or has passed on
		// that much of what it was sent.
		b.mu.Lock()
		s := b.stream
		b.mu.Unlock()
		switch {
		case s == nil:
			b.settle(r, errors.New("This tab is no connection"))
		case r.Op == "eof":
			s.put(nil)
		default:
			s.took(r.Limit)
		}
	case "plan":
		b.mu.Lock()
		p := b.shell.asTyped(r.Text, b.shell.plan)
		b.mu.Unlock()
		b.reply(r.ID, message{Plan: p})
	case "cycle":
		b.mu.Lock()
		p := b.shell.asTyped(r.Text, b.shell.cycle)
		b.mu.Unlock()
		b.reply(r.ID, message{Plan: p})
	case "run":
		b.mu.Lock()
		b.answerRun(r, b.run(r))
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
		b.answerRun(r, m)
		b.mu.Unlock()
	case "resize":
		b.mu.Lock()
		err := errIdle
		if b.current != nil {
			err = setSize(b.current.master, winsize{r.Rows, r.Cols, r.XPx, r.YPx})
			if errors.Is(err, os.ErrClosed) {
				err = errIdle // the program is ending: its terminal went ahead
			}
		}
		b.mu.Unlock()
		b.settle(r, err)
	case "signal":
		b.mu.Lock()
		err := errIdle
		if sig, known := signals[r.Signal]; !known {
			err = errors.New("no signal called " + strconv.Quote(r.Signal))
		} else if b.current != nil {
			err = b.current.signal(sig)
		}
		b.mu.Unlock()
		b.settle(r, err)
	case "setenv":
		b.mu.Lock()
		var err error
		switch {
		case r.Value == nil:
			delete(b.shell.Env, r.Name)
		case isName(r.Name):
			b.shell.Env[r.Name] = *r.Value
		default:
			err = errors.New(strconv.Quote(r.Name) + " can't be a variable's name")
		}
		b.sendState()
		b.mu.Unlock()
		b.settle(r, err)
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
		// The file browser opened a file: what `view` would answer, without a command (so
		// the last command's result stands).
		b.mu.Lock()
		m, problem := b.shell.open(&Plan{Name: "view", args: []string{r.Path}})
		b.mu.Unlock()
		if problem != "" {
			m = message{Result: "note", Note: &note{Kind: "error", Text: problem, Error: true}}
		}
		b.reply(r.ID, m)
	case "rc":
		go b.rc(r)
	case "import":
		go b.importSetup(r)
	case "writerc":
		b.writeRC(r)
	case "reloadrc":
		// The startup file changed (another tab saved it): start over from it.
		b.mu.Lock()
		err := errors.New("A program is running")
		if b.current == nil {
			for _, problem := range b.setUp(b.lang) {
				b.said("error", problem)
			}
			b.sendState()
			err = nil
		}
		b.mu.Unlock()
		b.settle(r, err)
	default:
		b.settle(r, errors.New("Swiftty's backend doesn't know the request "+strconv.Quote(r.Op)))
	}
}

// start gives the tab its variables (the machine's own, then the user's startup file)
// and reports it ready. No shell is started for this.
func (b *backend) start(r request) {
	b.mu.Lock()
	defer b.mu.Unlock()
	problems := b.setUp(r.Lang)
	b.shell.OpensHosts = r.Local
	// The folder the app names when it is one, else home, else the one folder that is
	// always there.
	b.shell.Cwd, b.shell.PrevCwd = "/", ""
	for _, wanted := range []string{r.Cwd, b.shell.home()} {
		if folder, absolute := plainFolder(wanted); absolute {
			if info, err := os.Stat(folder); err == nil && info.IsDir() {
				b.shell.Cwd = folder
				break
			}
		}
	}
	b.sendState()
	b.send(message{Ev: "ready"})
	for _, problem := range problems {
		b.said("error", problem)
	}
}

// setUp makes the tab's variables and aliases what a new tab's are, and returns what
// was wrong with the startup file. Call with mu held.
func (b *backend) setUp(lang string) []string {
	b.lang = lang
	b.shell.Env = baseEnvironment(lang, b.bridge)
	b.shell.Aliases = map[string]string{}
	text, err := os.ReadFile(rcPath(b.shell.home()))
	if errors.Is(err, fs.ErrNotExist) {
		return nil // a startup file is not a must
	}
	if err != nil {
		return []string{RCName + " can't be read: " + reason(err)}
	}
	return b.shell.readRC(string(text))
}

// answerRun answers a request to run something. When a program started, its output is
// followed from here on and not before: the app hears "started" first. Call with mu held.
func (b *backend) answerRun(r request, m message) {
	b.reply(r.ID, m)
	if m.Result == "started" {
		go b.current.follow()
	}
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
	} else if r.Program {
		p = s.asProgram(text)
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
		path, args, env, err := b.bridge.command(text, dir, s.Env, s.Aliases)
		if err != nil {
			discard(dir)
			return done(note{Kind: "error", Text: "Couldn't get " + b.bridge.name + " ready: " + err.Error(), Error: true})
		}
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
		// As a command, opening a file succeeds or fails like any other.
		m, problem := s.open(p)
		if problem != "" {
			return done(note{Kind: "error", Text: problem, Error: true})
		}
		s.LastExit = 0
		b.sendState()
		return m
	case "ssh":
		// The app walks the person through connecting, and opens a tab there.
		destination, _ := sshDestination(p.args)
		s.LastExit = 0
		b.sendState()
		return message{Result: "connect", Path: destination}
	case "clear":
		return message{Result: "clear"}
	case "exit":
		remove, problem := s.leaving(p.args)
		if problem != "" {
			return done(note{Kind: "error", Text: problem, Error: true})
		}
		return message{Result: "exit", RemoveBackend: remove}
	}
	return message{Result: "refused"}
}

// open answers a file for the app's editor (edit) or its viewer (view): where it is, how
// large, and its text when it is text of a size to hand over at once. The editor takes
// text only, and opens a file that isn't there yet empty; the viewer takes anything (an
// image, a film, a PDF) and fetches what isn't text itself (see bytes).
//
// It only looks: the answer, or what stands in the way. What that means for the tab is
// the caller's to say.
func (s *Shell) open(p *Plan) (message, string) {
	editing := p.Name == "edit"
	if len(p.args) != 1 {
		if editing {
			return message{}, "edit opens one file: edit notes.txt"
		}
		return message{}, "view shows one file: view photo.jpg"
	}
	path := s.absolute(p.args[0])
	shown := s.abbreviated(path)
	info, err := os.Stat(path)
	switch {
	case err == nil && info.IsDir():
		return message{}, shown + " is a folder"
	case err == nil && !info.Mode().IsRegular():
		return message{}, shown + " isn't a file that can be opened"
	case err == nil && editing && info.Size() > textAtOnce:
		return message{}, shown + " is too large to edit here (" + strconv.FormatInt(info.Size()/megabyte, 10) + " MB)"
	case err != nil && !errors.Is(err, fs.ErrNotExist):
		return message{}, "Can't open " + shown + ": " + reason(err)
	case err != nil && !editing:
		return message{}, "No file at " + shown
	case err != nil:
		// A new file: its folder must be there to save it into.
		if parent, err := os.Stat(filepath.Dir(path)); err != nil || !parent.IsDir() {
			return message{}, "No folder at " + s.abbreviated(filepath.Dir(path))
		}
		return message{Result: p.Name, Path: path}, ""
	}
	size := info.Size()
	m := message{Result: p.Name, Path: path, Size: &size}
	if size <= textAtOnce {
		data, err := os.ReadFile(path)
		if err != nil {
			return message{}, "Can't read " + shown + ": " + reason(err)
		}
		if utf8.Valid(data) && bytes.IndexByte(data, 0) < 0 {
			text := string(data)
			m.Out = &text
		}
	} else if file, err := os.Open(path); err != nil {
		return message{}, "Can't read " + shown + ": " + reason(err)
	} else {
		file.Close()
	}
	if editing && m.Out == nil {
		return message{}, shown + " isn't a text file"
	}
	return m, ""
}

// bytes answers a stretch of a file, for the viewer of a tab on another machine: it
// brings the file over piece by piece.
func (b *backend) bytes(r request) {
	if r.ID == nil {
		b.settle(r, errors.New("asked without an id, which the answer goes by"))
		return
	}
	b.mu.Lock()
	path := b.shell.absolute(r.Path)
	b.mu.Unlock()
	limit := r.Limit
	if limit <= 0 || limit > pieceAtMost {
		limit = pieceAtMost
	}
	file, err := os.Open(path)
	if err != nil {
		b.reply(r.ID, refused("Can't read "+path+": "+reason(err)))
		return
	}
	defer file.Close()
	piece := make([]byte, limit)
	n, err := file.ReadAt(piece, r.Offset)
	if err != nil && err != io.EOF {
		b.reply(r.ID, refused("Can't read "+path+": "+reason(err)))
		return
	}
	// As they are, in a frame of their own kind: 'B' = the request's id (4 bytes), then the bytes.
	answer := make([]byte, 4+n)
	binary.BigEndian.PutUint32(answer, uint32(*r.ID))
	copy(answer[4:], piece[:n])
	b.frame('B', answer)
}

// spawn starts a program on a new pseudo-terminal. Call with mu held, and follow the
// program once the app has been told it started (see answerRun).
func (b *backend) spawn(path string, args []string, env map[string]string, stateDir string, viaShell bool, r request) message {
	failed := func(err error) message {
		if stateDir != "" {
			discard(stateDir)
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
	roused, rouse, err := os.Pipe()
	if err == nil {
		// Whether it can be watched is found out now, not once a program depends on it.
		_, err = readable(false, roused)
	}
	if err != nil {
		if roused != nil {
			roused.Close()
			rouse.Close()
		}
		return failed(err)
	}
	env["PWD"] = b.shell.Cwd
	cmd, master, err := startOnPTY(path, args, envList(env), b.shell.Cwd, winsize{r.Rows, r.Cols, r.XPx, r.YPx})
	if err != nil {
		roused.Close()
		rouse.Close()
		return failed(err)
	}
	run := &running{cmd: cmd, master: master, keys: newKeys(master, roused), viaShell: viaShell, stateDir: stateDir,
		exited: make(chan struct{}), hungUp: make(chan struct{}), roused: roused,
		rouse: sync.OnceFunc(func() { rouse.Close() })}
	run.tab = b
	b.current = run
	b.programs.Add(1)
	go run.wait()
	return message{Result: "started", ViaShell: viaShell}
}

// follow is a program's time in its tab, from the answer that it started to the "exit"
// that says it is over. This one goroutine sends everything the program prints, as it
// comes, and then the exit: so the app hears all of the output, then that it ended, and
// nothing of that program afterwards.
//
// It waits in one place only: for the terminal to have something to read, or to be
// roused (see ready). Reading itself never waits. So it can always be reached: by the
// program's end, and by the tab closing.
func (run *running) follow() {
	buffer := make([]byte, ioChunk)
	terminal := true // the terminal is there, and may have more to say
	gone := func() {
		terminal = false
		run.master.Close()
	}
	lost := func(err error) {
		complain("lost the terminal of " + run.cmd.Path + ": " + err.Error())
		gone()
	}
	// take reads what the terminal has now, and says how much that was.
	take := func() int {
		n, err := readNow(run.master, buffer)
		if err != nil {
			gone() // nothing holds the other end any more
		}
		return n
	}
	for terminal {
		ready, err := readable(true, run.master, run.roused)
		if err != nil {
			lost(err)
		} else if ready[1] {
			break
		} else if n := take(); n > 0 {
			run.print(buffer[:n])
		}
	}
	select {
	case <-run.exited:
	case <-run.hungUp:
	}
	select {
	case <-run.hungUp:
		// The tab closed. Its terminal goes at once, as a closed window's does: nothing is
		// reading or writing it (nothing ever waits doing so), so closing it closes it. What
		// runs on it is told by the kernel, and finds it gone. Then the program's end is
		// waited for, which hangUp sees to.
		if terminal {
			gone()
		}
	default:
	}
	<-run.exited
	// The program has ended. What it printed last is still in its terminal, and goes to
	// the app first: all that can be read now. A background job it left behind may hold
	// the terminal open and keep printing; that must not hold back the end, so no more is
	// taken than a terminal can have held when the program ended.
	for sent := 0; terminal && sent < terminalHolds; {
		ready, err := readable(false, run.master)
		if err != nil {
			lost(err)
			break
		}
		n := 0
		if ready[0] {
			n = take()
		}
		if n == 0 {
			break
		}
		run.print(buffer[:n])
		sent += n
	}
	run.finish()
	// A job left behind may still hold the terminal. What it prints from here on belongs
	// to no command: it is read and dropped until the job lets go, so the job isn't
	// stopped by a terminal nobody reads.
	for terminal {
		if _, err := readable(true, run.master); err != nil {
			lost(err)
		} else {
			take()
		}
	}
}

// finish takes what an ended program leaves behind and tells the app it is over, in the
// tab the program runs in by now.
func (run *running) finish() {
	b := run.held()
	defer b.programs.Done()
	defer b.mu.Unlock()
	run.roused.Close()
	run.keys.end()
	if run.stateDir != "" {
		snap, err := readSnapshot(run.stateDir)
		if err != nil {
			b.said("shell", "What "+b.bridge.name+" left of its folder and variables can't be read: "+reason(err))
		} else if snap != nil {
			b.shell.Env = snap.env
			if folder, absolute := plainFolder(snap.cwd); absolute && folder != b.shell.Cwd {
				if info, err := os.Stat(folder); err == nil && info.IsDir() {
					b.shell.PrevCwd, b.shell.Cwd = b.shell.Cwd, folder
				}
			}
		}
		discard(run.stateDir)
	}
	b.shell.LastExit = run.code
	b.current = nil
	b.sendState()
	b.send(message{Ev: "exit", Code: &run.code})
}

// isFolder says whether a folder's entry is a folder itself, or a link to one.
func isFolder(item fs.DirEntry, full string) bool {
	if item.Type()&fs.ModeSymlink != 0 {
		info, err := os.Stat(full)
		return err == nil && info.IsDir()
	}
	return item.IsDir()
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
		full := filepath.Join(dir, name)
		isDir := isFolder(item, full)
		out = append(out, entry{Name: name, Dir: isDir, Exec: !isDir && syscall.Access(full, mayRun) == nil})
		if r.Limit > 0 && len(out) >= r.Limit {
			break
		}
	}
	b.reply(r.ID, message{Entries: &out})
}

// names answers which programs several folders hold (the PATH), in one round trip. The
// folders are read as a command's name is looked up in them (see candidates): against
// the tab's folder when they aren't absolute, and through links.
func (b *backend) names(r request) {
	b.mu.Lock()
	dirs := make([]string, len(r.Dirs))
	for i, dir := range r.Dirs {
		dirs[i] = b.shell.pathFolder(dir)
	}
	b.mu.Unlock()
	seen := map[string]bool{}
	for _, dir := range dirs {
		items, err := os.ReadDir(dir)
		if err != nil {
			continue // a PATH names folders that aren't there: they hold no programs
		}
		for _, item := range items {
			full := filepath.Join(dir, item.Name())
			if !seen[item.Name()] && !isFolder(item, full) && syscall.Access(full, mayRun) == nil {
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
	if limit <= 0 {
		limit = captureUsual
	} else if limit > captureAtMost {
		limit = captureAtMost
	}
	ctx, cancel := context.WithTimeout(context.Background(), capturePatience)
	defer cancel()
	cmd := apart(ctx, path, r.Argv[1:]...)
	cmd.Env = envList(env)
	cmd.Dir = cwd
	// What it prints past the limit is read and dropped as it comes: the program isn't
	// held up or cut short by printing more (how it ends stays its own doing), and no
	// more than the limit is ever kept.
	printed := &firstOf{limit: limit}
	cmd.Stdout = printed
	err := cmd.Run()
	code := 0
	if err != nil {
		code = -1
		var exit *exec.ExitError
		if errors.As(err, &exit) && exit.ExitCode() >= 0 {
			code = exit.ExitCode()
		}
	}
	out := strings.ToValidUTF8(string(printed.kept), "\uFFFD")
	b.reply(r.ID, message{Out: &out, Code: &code})
}

// firstOf keeps the first of what is written to it, up to a limit, and lets the rest
// go by.
type firstOf struct {
	kept  []byte
	limit int
}

func (f *firstOf) Write(p []byte) (int, error) {
	if room := f.limit - len(f.kept); room > 0 {
		f.kept = append(f.kept, p[:min(room, len(p))]...)
	}
	return len(p), nil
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
	data, err := io.ReadAll(io.LimitReader(file, readAtMost))
	if err != nil {
		b.reply(r.ID, message{})
		return
	}
	out := strings.ToValidUTF8(string(data), "\uFFFD")
	b.reply(r.ID, message{Out: &out})
}

// write saves a text file: the editor's, or a plugin's (its folders are made when missing).
func (b *backend) write(r request) {
	b.mu.Lock()
	path := b.shell.absolute(r.Path)
	shown := b.shell.abbreviated(path)
	b.mu.Unlock()
	if r.Path == "" {
		b.reply(r.ID, refused("No file was named"))
		return
	}
	err := os.MkdirAll(filepath.Dir(path), 0o755)
	if err == nil {
		err = saveFile(path, []byte(r.Text))
	}
	if err != nil {
		b.reply(r.ID, refused("Couldn't write "+shown+": "+reason(err)))
		return
	}
	b.reply(r.ID, message{Result: "written", Path: path})
}

// rc answers the startup file as it is (nothing when there is none), where it lives,
// and the shell whose setup could be brought over.
func (b *backend) rc(r request) {
	b.mu.Lock()
	path := rcPath(b.shell.home())
	shown := b.shell.abbreviated(path)
	shell := loginShell(b.shell.Env)
	b.mu.Unlock()
	m := message{Path: path, Shell: shell.name}
	data, err := os.ReadFile(path)
	switch {
	case err == nil:
		out := string(data)
		m.Out = &out
	case !errors.Is(err, fs.ErrNotExist):
		// There is one, but not to be read: not the same as none.
		m.Note = &note{Kind: "error", Text: "Can't read " + shown + ": " + reason(err), Error: true}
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
	found, err := shell.importSnapshot(base, base["HOME"])
	if err != nil {
		b.reply(r.ID, message{Shell: shell.name, Note: &note{Kind: "error", Text: err.Error(), Error: true}})
		return
	}
	out := rcText(base, found, shell.name)
	b.reply(r.ID, message{Shell: shell.name, Out: &out})
}

// writeRC saves the startup file and makes the tab what a new tab would now be. The
// file is the user's alone to read: it is where tokens and the like get exported.
func (b *backend) writeRC(r request) {
	b.mu.Lock()
	defer b.mu.Unlock()
	path := rcPath(b.shell.home())
	if err := replaceFile(path, []byte(r.Text), 0o600); err != nil {
		b.reply(r.ID, message{Result: "note", Note: &note{Kind: "error", Text: "Couldn't write " + b.shell.abbreviated(path) + ": " + reason(err), Error: true}})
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
