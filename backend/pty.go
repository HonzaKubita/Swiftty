package main

import (
	"errors"
	"io"
	"os"
	"os/exec"
	"syscall"
	"unsafe"
)

// ioctl asks the kernel something about a descriptor. What it points at is handed over
// as a pointer and only becomes a number inside the call itself: the one place the
// rules for unsafe.Pointer allow that.
func ioctl(fd uintptr, request uintptr, arg unsafe.Pointer) error {
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, request, uintptr(arg)); errno != 0 {
		return errno
	}
	return nil
}

// withDescriptor runs f with an open file's descriptor, which stays the file's own for
// as long as f takes, even when another goroutine closes the file meanwhile. For a file
// that is closed already there is no descriptor to run f with: os.ErrClosed.
func withDescriptor(file *os.File, f func(fd uintptr)) error {
	conn, err := file.SyscallConn()
	if err != nil {
		return err
	}
	if conn.Control(f) != nil {
		// The one thing that keeps Control from running f; it says so in words of its own.
		return os.ErrClosed
	}
	return nil
}

// fileIoctl is ioctl on an open file.
func fileIoctl(file *os.File, request uintptr, arg unsafe.Pointer) error {
	var failed error
	if err := withDescriptor(file, func(fd uintptr) { failed = ioctl(fd, request, arg) }); err != nil {
		return err
	}
	return failed
}

type winsize struct{ Rows, Cols, XPixel, YPixel uint16 }

func setSize(f *os.File, size winsize) error {
	return fileIoctl(f, syscall.TIOCSWINSZ, unsafe.Pointer(&size))
}

// foregroundGroup is the process group the terminal sends ⌃C to. 0 when there is none
// to name: no group holds the terminal, or the terminal is gone.
func foregroundGroup(master *os.File) int {
	var group int32
	if fileIoctl(master, syscall.TIOCGPGRP, unsafe.Pointer(&group)) != nil {
		return 0
	}
	return int(group)
}

// startOnPTY starts a program on a new pseudo-terminal of the given size, as the leader
// of a new session with that terminal as its controlling terminal.
func startOnPTY(path string, args []string, env []string, dir string, size winsize) (*exec.Cmd, *os.File, error) {
	master, slaveName, err := openPTY()
	if err != nil {
		return nil, nil, err
	}
	slave, err := os.OpenFile(slaveName, os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		master.Close()
		return nil, nil, err
	}
	defer slave.Close()
	if err = setLineModes(slave); err == nil {
		err = setSize(master, size)
	}
	if err == nil {
		// Non-blocking from here on, and only now: see ready for why not sooner.
		var refused error
		if err = withDescriptor(master, func(fd uintptr) { refused = syscall.SetNonblock(int(fd), true) }); err == nil {
			err = refused
		}
	}
	if err == nil {
		// Whether the terminal can be watched is found out before a program depends on it.
		_, err = readable(false, master)
	}
	if err != nil {
		master.Close()
		return nil, nil, err
	}
	// The program is started as it is. A script without a "#!" line fails here (see
	// isExecFormat): Swiftty doesn't hand it to some shell.
	cmd := &exec.Cmd{Path: path, Args: append([]string{path}, args...), Env: env, Dir: dir,
		Stdin: slave, Stdout: slave, Stderr: slave,
		SysProcAttr: &syscall.SysProcAttr{Setsid: true, Setctty: true, Ctty: 0}}
	if err := cmd.Start(); err != nil {
		master.Close()
		return nil, nil, err
	}
	return cmd, master, nil
}

func isExecFormat(err error) bool { return errors.Is(err, syscall.ENOEXEC) }

// setLineModes gives the terminal a normal interactive line: echo, line editing, signals.
func setLineModes(slave *os.File) error {
	var t syscall.Termios
	if err := fileIoctl(slave, ioctlGetTermios, unsafe.Pointer(&t)); err != nil {
		return err
	}
	t.Iflag |= syscall.ICRNL | syscall.IXON | syscall.BRKINT | syscall.IUTF8
	t.Oflag |= syscall.OPOST | syscall.ONLCR
	t.Lflag |= syscall.ICANON | syscall.ISIG | syscall.IEXTEN | syscall.ECHO | syscall.ECHOE | syscall.ECHOK |
		syscall.ECHOKE | syscall.ECHOCTL
	t.Cc[syscall.VINTR] = 3
	t.Cc[syscall.VEOF] = 4
	t.Cc[syscall.VERASE] = 0x7f
	// No ^Z: there is no shell behind the program to bring a stopped job back.
	t.Cc[syscall.VSUSP] = disabledChar
	return fileIoctl(slave, ioctlSetTermios, unsafe.Pointer(&t))
}

// MARK: A terminal that is never waited inside

// Nothing in the backend waits inside a read from a terminal or a write to one: a
// goroutine that did could not be reached, and a file that is being read or written
// isn't closed by closing it. So a terminal's master is a non-blocking descriptor: a
// read or write that can't go ahead says so at once (readNow, writeNow), and the waiting
// is done by select(2) (ready), on the terminal together with whatever else should end
// the wait.
//
// It is select and not Go's own waiting on files, because for that Go puts the
// descriptor in the kernel's event queue, and on macOS that queue doesn't work for
// terminals (golang/go#22099). Go only does so for a file that is non-blocking when it is
// handed over: the master becomes an *os.File first and non-blocking after (see
// startOnPTY), and is read and written here with the system's calls directly.

// A descriptor set as select(2) takes it: one bit per descriptor, in words whose size
// differs between systems.
const (
	fdSetWord = int(unsafe.Sizeof(syscall.FdSet{}.Bits[0])) * 8
	fdSetSize = int(unsafe.Sizeof(syscall.FdSet{})) * 8
)

// errUnwatchable says a file's descriptor is past what select(2) can watch.
var errUnwatchable = errors.New("too many files are open to watch another terminal")

// ready says which of the files in reads can be read without waiting (there is something
// to read, or the other end is gone, which reading then tells) and which of those in
// writes have room to be written to. With wait set it first waits until one of them at
// least is so.
//
// Asking this way is also what counts what a program that has just ended left in its
// terminal: on Linux that is on its way through the kernel for a moment, and asking
// whether the terminal can be read waits for it.
func ready(wait bool, reads, writes []*os.File) (canRead, canWrite []bool, err error) {
	files := append(append([]*os.File{}, reads...), writes...)
	fds := make([]int, 0, len(files))
	// Each file's descriptor is held until select is done with all of them.
	var hold func(rest []*os.File)
	hold = func(rest []*os.File) {
		if len(rest) == 0 {
			canRead, canWrite, err = selectReady(fds[:len(reads)], fds[len(reads):], wait)
			return
		}
		held := withDescriptor(rest[0], func(fd uintptr) {
			fds = append(fds, int(fd))
			hold(rest[1:])
		})
		if held != nil {
			err = held
		}
	}
	hold(files)
	return canRead, canWrite, err
}

// readable is ready for files that are only read.
func readable(wait bool, files ...*os.File) ([]bool, error) {
	canRead, _, err := ready(wait, files, nil)
	return canRead, err
}

func selectReady(reads, writes []int, wait bool) ([]bool, []bool, error) {
	fill := func(fds []int) (set syscall.FdSet, highest int, err error) {
		for _, fd := range fds {
			if fd < 0 || fd >= fdSetSize {
				return set, 0, errUnwatchable
			}
			set.Bits[fd/fdSetWord] |= 1 << (uint(fd) % uint(fdSetWord))
			highest = max(highest, fd)
		}
		return set, highest, nil
	}
	left := func(set *syscall.FdSet, fds []int) []bool {
		in := make([]bool, len(fds))
		for i, fd := range fds {
			in[i] = set.Bits[fd/fdSetWord]&(1<<(uint(fd)%uint(fdSetWord))) != 0
		}
		return in
	}
	for {
		readSet, highestRead, err := fill(reads)
		if err != nil {
			return nil, nil, err
		}
		writeSet, highestWrite, err := fill(writes)
		if err != nil {
			return nil, nil, err
		}
		var timeout *syscall.Timeval
		if !wait {
			timeout = &syscall.Timeval{}
		}
		err = selectFiles(max(highestRead, highestWrite)+1, &readSet, &writeSet, timeout)
		if err == syscall.EINTR {
			continue // a signal for the backend came in between: nothing was looked at yet
		}
		if err != nil {
			return nil, nil, err
		}
		return left(&readSet, reads), left(&writeSet, writes), nil
	}
}

// readNow reads what a non-blocking file has to read right now. Nothing, without an
// error, when that is nothing at the moment; io.EOF when the other end is gone and
// everything it sent has been read (a terminal on Linux says so with an error of its own).
func readNow(file *os.File, buffer []byte) (int, error) {
	var n int
	var failed error
	held := withDescriptor(file, func(fd uintptr) {
		for {
			if n, failed = syscall.Read(int(fd), buffer); failed != syscall.EINTR {
				return
			}
		}
	})
	switch {
	case held != nil:
		return 0, held
	case failed == syscall.EAGAIN:
		return 0, nil
	case failed != nil:
		return 0, failed
	case n == 0:
		return 0, io.EOF
	}
	return n, nil
}

// writeNow writes as much to a non-blocking file as it has room for right now, and says
// how much that was: possibly nothing, without an error, when it is full.
func writeNow(file *os.File, data []byte) (int, error) {
	var n int
	var failed error
	held := withDescriptor(file, func(fd uintptr) {
		for {
			if n, failed = syscall.Write(int(fd), data); failed != syscall.EINTR {
				return
			}
		}
	})
	switch {
	case held != nil:
		return 0, held
	case failed == syscall.EAGAIN:
		return 0, nil
	case failed != nil:
		return 0, failed
	}
	return n, nil
}
