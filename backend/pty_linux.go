//go:build linux

package main

import (
	"os"
	"strconv"
	"syscall"
	"unsafe"
)

const (
	ioctlGetTermios = syscall.TCGETS
	ioctlSetTermios = syscall.TCSETS
	disabledChar    = 0
)

func openPTY() (*os.File, string, error) {
	fd, err := syscall.Open("/dev/ptmx", syscall.O_RDWR|syscall.O_NOCTTY|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, "", err
	}
	var unlock int32
	var number uint32
	if err = ioctl(uintptr(fd), syscall.TIOCSPTLCK, unsafe.Pointer(&unlock)); err == nil {
		err = ioctl(uintptr(fd), syscall.TIOCGPTN, unsafe.Pointer(&number))
	}
	if err != nil {
		syscall.Close(fd)
		return nil, "", err
	}
	return os.NewFile(uintptr(fd), "/dev/ptmx"), "/dev/pts/" + strconv.Itoa(int(number)), nil
}

// selectFiles is select(2): it leaves in the sets what can be read and written now.
func selectFiles(count int, read, write *syscall.FdSet, timeout *syscall.Timeval) error {
	_, err := syscall.Select(count, read, write, nil, timeout)
	return err
}
