package main

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
)

// How many links a path may lead through before it is taken to go in a circle (the
// kernel's own count on Linux).
const linkLimit = 40

// reason is what went wrong with a file, without the file's path: the message it goes
// into names the file its own way.
func reason(err error) string {
	var folder *folderError
	if errors.As(err, &folder) {
		return "no file can be made in its folder (" + reason(folder.err) + ")"
	}
	var failed *fs.PathError
	if errors.As(err, &failed) {
		return failed.Err.Error()
	}
	var linked *os.LinkError
	if errors.As(err, &linked) {
		return linked.Err.Error()
	}
	return err.Error()
}

// folderError says a file couldn't be made because of the folder it was to be in.
type folderError struct {
	dir string
	err error
}

func (e *folderError) Error() string { return "no file can be made in " + e.dir + ": " + reason(e.err) }
func (e *folderError) Unwrap() error { return e.err }

// writeTarget is the file that writing to a path changes: the path itself, or what it
// leads to when it is a link. A file kept elsewhere and linked into place (a startup
// file in a folder of dotfiles) is then replaced where it lives, and the link stays.
// The file need not be there yet; its folder must.
func writeTarget(path string) (string, error) {
	for hops := 0; hops < linkLimit; hops++ {
		slash := strings.LastIndexByte(path, '/')
		if slash < 0 {
			return "", &fs.PathError{Op: "open", Path: path, Err: fs.ErrInvalid}
		}
		// The folder as it really is, so that a link's ".." means what the kernel means by it.
		dir, err := filepath.EvalSymlinks(path[:slash+1])
		if err != nil {
			return "", err
		}
		path = filepath.Join(dir, path[slash+1:])
		info, err := os.Lstat(path)
		if errors.Is(err, fs.ErrNotExist) || (err == nil && info.Mode()&fs.ModeSymlink == 0) {
			return path, nil
		}
		if err != nil {
			return "", err
		}
		to, err := os.Readlink(path)
		if err != nil {
			return "", err
		}
		if filepath.IsAbs(to) {
			path = to
		} else {
			path = dir + "/" + to
		}
	}
	return "", &fs.PathError{Op: "open", Path: path, Err: syscall.ELOOP}
}

// Tells apart the files that are being written at the same time.
var writes atomic.Uint64

// replaceFile gives a file its contents whole or not at all: they are written to a new
// file next to it, which then takes its place in one step. A reader (another tab reading
// the startup file) sees the old file or the new one, never half of one, and a write
// that fails leaves what was there. The file that results is a new one, with the given
// permissions (less what the umask takes away): this is for the backend's own files and
// for files that aren't there yet. One that people keep is written with saveFile.
func replaceFile(path string, data []byte, permissions fs.FileMode) error {
	target, err := writeTarget(path)
	if err != nil {
		return err
	}
	if info, err := os.Stat(target); err == nil && !info.Mode().IsRegular() {
		return &fs.PathError{Op: "write", Path: target, Err: errors.New("not a file that can be replaced")}
	} else if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	// A name of its own in the same folder (one step to the real name needs the same
	// disk). One left behind by a backend that died is passed over.
	dir := filepath.Dir(target)
	var file *os.File
	var temp string
	for file == nil {
		temp = filepath.Join(dir, "."+filepath.Base(target)+".swiftty-"+
			strconv.Itoa(os.Getpid())+"-"+strconv.FormatUint(writes.Add(1), 10))
		file, err = os.OpenFile(temp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, permissions)
		if err != nil && !errors.Is(err, fs.ErrExist) {
			return &folderError{dir, err}
		}
	}
	_, err = file.Write(data)
	if err == nil {
		err = file.Sync()
	}
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Rename(temp, target)
	}
	if err != nil {
		return errors.Join(err, os.Remove(temp))
	}
	return nil
}

// saveFile gives a file that people keep its new contents (the editor's Save, a
// plugin's write). A file that is there is written where it is, so it stays the file it
// was: under its other names, with its permissions, its owner and whatever else is
// attached to it, and for whoever has it open or mounted. Only one that isn't there yet
// is made the way replaceFile makes files.
func saveFile(path string, data []byte) error {
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_TRUNC, 0)
	if errors.Is(err, fs.ErrNotExist) {
		return replaceFile(path, data, 0o644)
	}
	if err != nil {
		return err
	}
	_, err = file.Write(data)
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	return err
}

// discard removes a folder of the backend's own that is no longer needed.
func discard(dir string) {
	if err := os.RemoveAll(dir); err != nil {
		complain("couldn't remove " + dir + ": " + reason(err))
	}
}

// complain says something went wrong that no request is waiting to hear about. It goes
// to the backend's error output, whose last words the app shows when the backend ends.
func complain(text string) {
	os.Stderr.WriteString("swiftty-backend: " + text + "\n")
}
