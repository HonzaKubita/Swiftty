package main

import (
	"os"
	"os/exec"
	"syscall"
	"unsafe"
)

func ioctl(fd uintptr, request uintptr, arg uintptr) error {
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, request, arg); errno != 0 {
		return errno
	}
	return nil
}

type winsize struct{ Rows, Cols, XPixel, YPixel uint16 }

func setSize(f *os.File, size winsize) {
	ioctl(f.Fd(), syscall.TIOCSWINSZ, uintptr(unsafe.Pointer(&size)))
}

// foregroundGroup is the process group the terminal sends ⌃C to, or 0.
func foregroundGroup(master *os.File) int {
	var group int32
	if ioctl(master.Fd(), syscall.TIOCGPGRP, uintptr(unsafe.Pointer(&group))) != nil {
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
	setLineModes(slave.Fd())
	setSize(master, size)

	start := func(path string, args []string) (*exec.Cmd, error) {
		cmd := &exec.Cmd{Path: path, Args: append([]string{path}, args...), Env: env, Dir: dir,
			Stdin: slave, Stdout: slave, Stderr: slave,
			SysProcAttr: &syscall.SysProcAttr{Setsid: true, Setctty: true, Ctty: 0}}
		return cmd, cmd.Start()
	}
	// A script without a "#!" line doesn't start: Swiftty doesn't hand it to some shell.
	cmd, err := start(path, args)
	if err != nil {
		master.Close()
		return nil, nil, err
	}
	return cmd, master, nil
}

func isExecFormat(err error) bool {
	if err == syscall.ENOEXEC {
		return true
	}
	if pe, ok := err.(*os.PathError); ok {
		return pe.Err == syscall.ENOEXEC
	}
	if ee, ok := err.(*exec.Error); ok {
		return ee.Err == syscall.ENOEXEC
	}
	return false
}

// setLineModes gives the terminal a normal interactive line: echo, line editing, signals.
func setLineModes(fd uintptr) {
	var t syscall.Termios
	if ioctl(fd, ioctlGetTermios, uintptr(unsafe.Pointer(&t))) != nil {
		return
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
	ioctl(fd, ioctlSetTermios, uintptr(unsafe.Pointer(&t)))
}
