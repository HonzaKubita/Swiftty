#ifndef SWIFTTY_CPTY_H
#define SWIFTTY_CPTY_H

#include <sys/types.h>

/// Starts `path` with `argv` and `envp` on a new pseudo-terminal of the given size, as
/// the leader of a new session with that terminal as its controlling terminal, in `cwd`
/// (ignored when NULL or missing). Returns the child's pid and stores the terminal's
/// master side in `*master`, or returns -1 with errno set.
pid_t swiftty_spawn_on_pty(const char *path, char *const argv[], char *const envp[], const char *cwd,
                           unsigned short columns, unsigned short rows,
                           unsigned short width_px, unsigned short height_px, int *master);

/// Sets the pseudo-terminal's size; the foreground program gets SIGWINCH.
int swiftty_set_pty_size(int master, unsigned short columns, unsigned short rows,
                         unsigned short width_px, unsigned short height_px);

/// The exit code from a wait status: the code itself, or 128 + the signal that ended it.
int swiftty_exit_code(int status);

#endif
