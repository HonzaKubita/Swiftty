//go:build darwin

package main

import (
	"bytes"
	"os"
	"syscall"
	"unsafe"
)

const (
	ioctlGetTermios = syscall.TIOCGETA
	ioctlSetTermios = syscall.TIOCSETA
	disabledChar    = 0xff
)

func openPTY() (*os.File, string, error) {
	fd, err := syscall.Open("/dev/ptmx", syscall.O_RDWR|syscall.O_NOCTTY|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, "", err
	}
	name := make([]byte, 128)
	if err = ioctl(uintptr(fd), syscall.TIOCPTYGRANT, nil); err == nil {
		if err = ioctl(uintptr(fd), syscall.TIOCPTYUNLK, nil); err == nil {
			err = ioctl(uintptr(fd), syscall.TIOCPTYGNAME, unsafe.Pointer(&name[0]))
		}
	}
	if err != nil {
		syscall.Close(fd)
		return nil, "", err
	}
	if end := bytes.IndexByte(name, 0); end >= 0 {
		name = name[:end]
	}
	return os.NewFile(uintptr(fd), "/dev/ptmx"), string(name), nil
}

// selectFiles is select(2): it leaves in the sets what can be read and written now.
func selectFiles(count int, read, write *syscall.FdSet, timeout *syscall.Timeval) error {
	return syscall.Select(count, read, write, nil, timeout)
}
