#include "CPty.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>

pid_t swiftty_spawn_on_pty(const char *path, char *const argv[], char *const envp[], const char *cwd,
                           unsigned short columns, unsigned short rows,
                           unsigned short width_px, unsigned short height_px, int *master) {
    struct winsize size = {.ws_row = rows, .ws_col = columns, .ws_xpixel = width_px, .ws_ypixel = height_px};
    struct termios modes;
    cfmakeraw(&modes);
    // A normal interactive line: canonical input, echo, signals, UTF-8 aware erase.
    modes.c_iflag = ICRNL | IXON | IXANY | IMAXBEL | BRKINT | IUTF8;
    modes.c_oflag = OPOST | ONLCR;
    modes.c_cflag = CREAD | CS8 | HUPCL;
    modes.c_lflag = ICANON | ISIG | IEXTEN | ECHO | ECHOE | ECHOK | ECHOKE | ECHOCTL;
    modes.c_cc[VEOF] = 4;
    modes.c_cc[VEOL] = 255;
    modes.c_cc[VEOL2] = 255;
    modes.c_cc[VERASE] = 0x7f;
    modes.c_cc[VWERASE] = 23;
    modes.c_cc[VKILL] = 21;
    modes.c_cc[VREPRINT] = 18;
    modes.c_cc[VINTR] = 3;
    modes.c_cc[VQUIT] = 0x1c;
    // No ^Z: there is no shell behind the program to bring a stopped job back.
    modes.c_cc[VSUSP] = _POSIX_VDISABLE;
    modes.c_cc[VDSUSP] = _POSIX_VDISABLE;
    modes.c_cc[VSTART] = 17;
    modes.c_cc[VSTOP] = 19;
    modes.c_cc[VLNEXT] = 22;
    modes.c_cc[VDISCARD] = 15;
    modes.c_cc[VMIN] = 1;
    modes.c_cc[VTIME] = 0;
    modes.c_cc[VSTATUS] = 20;
    cfsetispeed(&modes, B38400);
    cfsetospeed(&modes, B38400);

    int fd = -1;
    pid_t pid = forkpty(&fd, NULL, &modes, &size);
    if (pid < 0) return -1;
    if (pid == 0) {
        // The child: only async-signal-safe calls from here to exec.
        if (cwd != NULL) (void)chdir(cwd);
        // The app ignores or blocks some signals; a shell expects the defaults.
        sigset_t none;
        sigemptyset(&none);
        sigprocmask(SIG_SETMASK, &none, NULL);
        for (int sig = 1; sig < NSIG; sig++) signal(sig, SIG_DFL);
        // Nothing of the app's leaks into the program.
        for (int other = 3; other < 1024; other++) close(other);
        execve(path, argv, envp);
        if (errno == ENOEXEC) {
            // A script without a "#!" line: run it with sh, as shells do.
            char *script[258] = {"/bin/sh", (char *)path};
            int n = 2;
            for (int a = 1; argv[a] != NULL && n < 257; a++) script[n++] = argv[a];
            script[n] = NULL;
            execve("/bin/sh", script, envp);
        }
        _exit(errno == ENOENT ? 127 : 126);
    }
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    *master = fd;
    return pid;
}

int swiftty_set_pty_size(int master, unsigned short columns, unsigned short rows,
                         unsigned short width_px, unsigned short height_px) {
    struct winsize size = {.ws_row = rows, .ws_col = columns, .ws_xpixel = width_px, .ws_ypixel = height_px};
    return ioctl(master, TIOCSWINSZ, &size);
}

int swiftty_exit_code(int status) {
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return -1;
}
