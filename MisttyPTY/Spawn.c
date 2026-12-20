#include "MisttyPTY.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>
#include <util.h>

int mistty_wait(pid_t pid, int *status, int block) {
    int result, raw;
    do {
        result = waitpid(pid, &raw, block ? 0 : WNOHANG);
    } while (result < 0 && errno == EINTR);
    if (result > 0)
        *status = WIFEXITED(raw) ? WEXITSTATUS(raw) : 128 + WTERMSIG(raw);
    return result;
}

int mistty_resize(int fd, struct winsize size) {
    return ioctl(fd, TIOCSWINSZ, &size);
}

static void child_error(int fd) {
    int error = errno;
    while (write(fd, &error, sizeof error) < 0 && errno == EINTR) {}
    _exit(127);
}

static int launch(int *master, char *const argv[], const char *cwd,
                  char *const env[], struct winsize size, int channel[2],
                  const posix_spawnattr_t *attributes) {
    for (int i = 0; i < 2; i++) {
        if (channel[i] < 3) {
            int copy = fcntl(channel[i], F_DUPFD, 3);
            if (copy < 0) return -1;
            close(channel[i]);
            channel[i] = copy;
        }
        if (fcntl(channel[i], F_SETFD, FD_CLOEXEC) < 0) return -1;
    }

    sigset_t empty;
    sigemptyset(&empty);
    const int max_fd = getdtablesize();
    pid_t pid = forkpty(master, NULL, NULL, &size);
    if (pid == 0) {
        for (int fd = 3; fd < max_fd; fd++)
            if (fd != channel[1]) close(fd);
        for (int i = 1; i < NSIG; i++)
            if (i != SIGKILL && i != SIGSTOP) signal(i, SIG_DFL);
        if (sigprocmask(SIG_SETMASK, &empty, NULL) || chdir(cwd))
            child_error(channel[1]);
        if (attributes)
            errno = posix_spawn(NULL, argv[0], NULL, attributes, argv, env);
        else
            execve(argv[0], argv, env);
        child_error(channel[1]);
    }
    if (pid < 0) return -1;
    close(channel[1]);
    channel[1] = -1;
    int failure = 0;
    if (fcntl(*master, F_SETFD, FD_CLOEXEC) < 0 ||
        fcntl(*master, F_SETFL, O_NONBLOCK) < 0) {
        failure = errno;
    } else {
        ssize_t n;
        do {
            n = read(channel[0], &failure, sizeof failure);
        } while (n < 0 && errno == EINTR);
        if (!n) return pid;
        if (n != sizeof failure) failure = n < 0 ? errno : EIO;
    }
    close(*master);
    kill(pid, SIGKILL);
    int status;
    mistty_wait(pid, &status, 1);
    errno = failure;
    return -1;
}

pid_t mistty_spawn(int *master, char *const argv[], const char *cwd,
                   char *const env[], struct winsize size, int suspended) {
    int channel[2];
    pid_t pid = -1;
    posix_spawnattr_t attributes;
    if (suspended) {
        int error = posix_spawnattr_init(&attributes);
        if (error) { errno = error; return -1; }
        error = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETEXEC | POSIX_SPAWN_START_SUSPENDED);
        if (error) {
            posix_spawnattr_destroy(&attributes);
            errno = error;
            return -1;
        }
    }
    if (pipe(channel) == 0) {
        pid = launch(master, argv, cwd, env, size, channel, suspended ? &attributes : NULL);
        int error = errno;
        close(channel[0]);
        if (channel[1] >= 0) close(channel[1]);
        errno = error;
    }
    if (suspended) {
        int error = errno;
        posix_spawnattr_destroy(&attributes);
        errno = error;
    }
    return pid;
}
