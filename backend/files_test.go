package main

import (
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

func mode(t *testing.T, path string) os.FileMode {
	t.Helper()
	info, err := os.Lstat(path)
	if err != nil {
		t.Fatal(err)
	}
	return info.Mode()
}

func contents(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func inode(t *testing.T, path string) uint64 {
	t.Helper()
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	return uint64(info.Sys().(*syscall.Stat_t).Ino)
}

// What umask takes from a new file, so the tests hold under any.
func allowed(m os.FileMode) os.FileMode {
	umask := syscall.Umask(0)
	syscall.Umask(umask)
	return m &^ os.FileMode(umask)
}

// A file of the backend's own (the startup file) is replaced whole.
func TestAFileIsReplacedWhole(t *testing.T) {
	dir, _ := filepath.EvalSymlinks(t.TempDir())
	// A new file gets the permissions asked for; so does one that was there with others.
	file := dir + "/rc"
	expect(t, replaceFile(file, []byte("one"), 0o600), nil)
	expect(t, []any{contents(t, file), mode(t, file)}, []any{"one", os.FileMode(0o600)})
	os.Chmod(file, 0o644)
	before := inode(t, file)
	expect(t, replaceFile(file, []byte("two"), 0o600), nil)
	expect(t, []any{contents(t, file), mode(t, file), inode(t, file) != before}, []any{"two", os.FileMode(0o600), true})

	// A link stays a link: the file it leads to is the one replaced, also through a
	// second link, a relative one, and one whose file isn't there yet.
	os.MkdirAll(dir+"/dotfiles/shell", 0o755)
	os.WriteFile(dir+"/dotfiles/shell/rc", []byte("old"), 0o640)
	os.Symlink("shell/rc", dir+"/dotfiles/current")
	os.Symlink(dir+"/dotfiles/current", dir+"/.rc")
	expect(t, replaceFile(dir+"/.rc", []byte("new"), 0o600), nil)
	expect(t, []any{contents(t, dir+"/dotfiles/shell/rc"), mode(t, dir+"/dotfiles/shell/rc"), mode(t, dir+"/.rc")&os.ModeSymlink != 0, mode(t, dir+"/dotfiles/current")&os.ModeSymlink != 0},
		[]any{"new", os.FileMode(0o600), true, true})
	os.Symlink("../dotfiles/shell/later", dir+"/dotfiles/.later")
	expect(t, replaceFile(dir+"/dotfiles/.later", []byte("made"), 0o600), nil)
	expect(t, []any{contents(t, dir+"/dotfiles/shell/later"), mode(t, dir+"/dotfiles/.later")&os.ModeSymlink != 0}, []any{"made", true})

	// What can't be written leaves what was there, and nothing else, behind.
	os.Symlink("loop-b", dir+"/loop-a")
	os.Symlink("loop-a", dir+"/loop-b")
	for _, path := range []string{dir + "/no-such-folder/file", dir + "/dotfiles", dir + "/loop-a"} {
		if err := replaceFile(path, []byte("x"), 0o644); err == nil {
			t.Errorf("writing %s went through", path)
		}
	}
	left := []string{"", "/.rc", "/dotfiles", "/dotfiles/.later", "/dotfiles/current", "/dotfiles/shell",
		"/dotfiles/shell/later", "/dotfiles/shell/rc", "/loop-a", "/loop-b", "/rc"}
	if os.Getuid() != 0 {
		left = append(left[:8:8], append([]string{"/locked", "/locked/kept"}, left[8:]...)...)
		os.Mkdir(dir+"/locked", 0o755)
		os.WriteFile(dir+"/locked/kept", []byte("kept"), 0o644)
		os.Chmod(dir+"/locked", 0o555)
		defer os.Chmod(dir+"/locked", 0o755)
		// It is the folder that is in the way, and that is what is said.
		if err := replaceFile(dir+"/locked/kept", []byte("lost"), 0o644); err == nil {
			t.Error("a file in a folder that can't be written was replaced")
		} else if reason(err) != "no file can be made in its folder (permission denied)" {
			t.Errorf("the reason came out as %q", reason(err))
		}
		expect(t, contents(t, dir+"/locked/kept"), "kept")
	}
	var names []string
	filepath.WalkDir(dir, func(path string, _ os.DirEntry, _ error) error {
		names = append(names, path[len(dir):])
		return nil
	})
	expect(t, names, left)
}

// A file that people keep stays the file it was when it is saved.
func TestAFileThatIsThereIsWrittenWhereItIs(t *testing.T) {
	dir, _ := filepath.EvalSymlinks(t.TempDir())
	file := dir + "/script.sh"
	os.WriteFile(file, []byte("#!/bin/sh\necho a long first version\n"), 0o750)
	os.Chmod(file, 0o750)
	os.Link(file, dir+"/other-name")
	os.Symlink("script.sh", dir+"/link")
	before := inode(t, file)
	open, _ := os.Open(file) // someone who has it open (tail -f, a mounted file)
	defer open.Close()

	expect(t, saveFile(dir+"/link", []byte("#!/bin/sh\n")), nil)
	// The same file under all its names, with what it had; shorter now, with nothing left of the old end.
	expect(t, []any{contents(t, file), contents(t, dir+"/other-name"), inode(t, file) == before, mode(t, file), mode(t, dir+"/link")&os.ModeSymlink != 0},
		[]any{"#!/bin/sh\n", "#!/bin/sh\n", true, os.FileMode(0o750), true})
	seen := make([]byte, 64)
	n, _ := open.ReadAt(seen, 0)
	expect(t, string(seen[:n]), "#!/bin/sh\n")

	// One that isn't there yet is made, also where a link says it should be.
	expect(t, saveFile(dir+"/new.txt", []byte("new")), nil)
	expect(t, []any{contents(t, dir+"/new.txt"), mode(t, dir+"/new.txt")}, []any{"new", allowed(0o644)})
	os.Symlink("made-later.txt", dir+"/dangling")
	expect(t, saveFile(dir+"/dangling", []byte("through")), nil)
	expect(t, []any{contents(t, dir+"/made-later.txt"), mode(t, dir+"/dangling")&os.ModeSymlink != 0}, []any{"through", true})

	if os.Getuid() == 0 {
		return // root writes everywhere
	}
	// A file that may be written in a folder that may not: saving it needs only the file.
	os.Mkdir(dir+"/locked", 0o755)
	os.WriteFile(dir+"/locked/mine", []byte("old"), 0o644)
	os.WriteFile(dir+"/locked/not-mine", []byte("old"), 0o444)
	os.Chmod(dir+"/locked", 0o555)
	defer os.Chmod(dir+"/locked", 0o755)
	expect(t, saveFile(dir+"/locked/mine", []byte("saved")), nil)
	expect(t, contents(t, dir+"/locked/mine"), "saved")
	// What stands in the way is named: the file here, the folder there.
	expect(t, reason(saveFile(dir+"/locked/not-mine", []byte("x"))), "permission denied")
	expect(t, reason(saveFile(dir+"/locked/new", []byte("x"))), "no file can be made in its folder (permission denied)")
	expect(t, contents(t, dir+"/locked/not-mine"), "old")
}

func TestTheStartupFileIsWrittenForTheUserAlone(t *testing.T) {
	a := startApp(t, nil)
	home := os.Getenv("HOME")
	a.open(1, "/")
	// Kept elsewhere and linked into place, as people keep their dotfiles.
	os.Mkdir(home+"/dotfiles", 0o755)
	os.WriteFile(home+"/dotfiles/swifttyrc", []byte("export OLD=1\n"), 0o644)
	os.Symlink("dotfiles/swifttyrc", home+"/.swifttyrc")
	m := a.reply(a.ask(1, `{"op":"writerc","text":"export NEW=2\n"}`))
	expect(t, []any{m.Result, m.Path, m.Note}, []any{"written", home + "/.swifttyrc", (*note)(nil)})
	expect(t, []any{contents(t, home+"/dotfiles/swifttyrc"), mode(t, home+"/dotfiles/swifttyrc"), mode(t, home+"/.swifttyrc")&os.ModeSymlink != 0},
		[]any{"export NEW=2\n", os.FileMode(0o600), true})

	// A plugin's file: its folders are made, and what can't be written is said.
	m = a.reply(a.ask(1, `{"op":"write","path":"`+home+`/made/for/it.txt","text":"hello"}`))
	expect(t, []any{m.Result, contents(t, home+"/made/for/it.txt")}, []any{"written", "hello"})
	m = a.reply(a.ask(1, `{"op":"write","path":"`+home+`/made/for/it.txt/below","text":"hello"}`))
	if m.Result != "refused" || m.Note == nil || m.Note.Text == "" {
		t.Errorf("got %q %+v", m.Result, m.Note)
	}
	// The editor saving a file that is there: the same file afterwards.
	os.Chmod(home+"/made/for/it.txt", 0o755)
	before := inode(t, home+"/made/for/it.txt")
	m = a.reply(a.ask(1, `{"op":"write","path":"~/made/for/it.txt","text":"again"}`))
	expect(t, []any{m.Result, contents(t, home+"/made/for/it.txt"), mode(t, home+"/made/for/it.txt"), inode(t, home+"/made/for/it.txt") == before},
		[]any{"written", "again", os.FileMode(0o755), true})
}
