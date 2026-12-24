// Runs shell commands without blocking. Everything a command can do next (write, exit or run out of
// time) arrives on one kqueue, so the main loop watches a single descriptor.
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

enum { OUTPUT_LIMIT = 65536 };
enum { RESULT_NONE, RESULT_EXITED, RESULT_TIMED_OUT, RESULT_TOO_LONG };

/// Matches `ShellResult` in shell.blood.
typedef struct { uint32_t job, kind; int32_t code; uint32_t length; } Result;

typedef struct Job {
    uint32_t id;
    pid_t pid;
    int fd;
    size_t length;
    struct Job *next;
    // One spare byte tells output at the limit from output over it.
    char output[OUTPUT_LIMIT + 1];
} Job;

static int queue = -1;
static Job *jobs;
/// The job last returned by `sbar_shell_next`, kept for `sbar_shell_output`.
static Job *finished;

static int change(uintptr_t ident, int16_t filter, uint16_t flags, uint32_t notes, int64_t data, uint32_t id) {
    struct kevent event;
    EV_SET(&event, ident, filter, flags, notes, data, (void *)(uintptr_t)id);
    return kevent(queue, &event, 1, NULL, 0, NULL) < 0 ? errno : 0;
}

/// Kills what is left of the job's process group and forgets it. Returns its wait status.
static int end(Job *job) {
    for (Job **at = &jobs; *at; at = &(*at)->next) {
        if (*at != job) continue;
        *at = job->next;
        break;
    }
    change(job->id, EVFILT_TIMER, EV_DELETE, 0, 0, 0);
    change((uintptr_t)job->pid, EVFILT_PROC, EV_DELETE, 0, 0, 0);
    if (job->fd >= 0) close(job->fd);
    // Until it is reaped, the shell keeps its id from being reused for another group.
    kill(-job->pid, SIGKILL);
    int status = 0;
    while (waitpid(job->pid, &status, 0) < 0 && errno == EINTR) {}
    return status;
}

/// Reads what is waiting. Returns 0 once the output is over the limit.
static int drain(Job *job) {
    while (job->fd >= 0) {
        size_t space = sizeof job->output - job->length;
        if (!space) return 0;
        ssize_t count = read(job->fd, job->output + job->length, space);
        if (count > 0) {
            job->length += (size_t)count;
        } else if (count < 0 && errno == EINTR) {
            continue;
        } else if (count < 0 && errno == EAGAIN) {
            break;
        } else {
            close(job->fd);
            job->fd = -1;
        }
    }
    return job->length <= OUTPUT_LIMIT;
}

/// Returns a descriptor that is readable while results may be waiting, or -1.
int32_t sbar_shell_open(void) {
    if (queue >= 0) return -1;
    queue = kqueue();
    if (queue >= 0) fcntl(queue, F_SETFD, FD_CLOEXEC);
    return queue;
}

static int spawn(Job *job, char *script, int writer, int merge) {
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attributes);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&actions, writer, STDOUT_FILENO);
    if (merge) posix_spawn_file_actions_adddup2(&actions, writer, STDERR_FILENO);
    else posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    // The bar blocks or ignores some signals, which a command must not inherit.
    sigset_t all, none;
    sigfillset(&all);
    sigemptyset(&none);
    posix_spawnattr_setsigdefault(&attributes, &all);
    posix_spawnattr_setsigmask(&attributes, &none);
    posix_spawnattr_setpgroup(&attributes, 0);
    // Starting suspended leaves time to watch for the exit of even the shortest command.
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_START_SUSPENDED);
    char *arguments[] = {"/bin/sh", "-c", script, NULL};
    int error = posix_spawn(&job->pid, arguments[0], &actions, &attributes, arguments, environ);
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    return error;
}

/// Starts `/bin/sh -c` in its own process group. Returns 0 or an errno.
int32_t sbar_shell_run(uint32_t id, const uint8_t *bytes, size_t length, int32_t merge, uint64_t timeout_ms) {
    int ends[2];
    if (pipe(ends)) return errno;
    fcntl(ends[0], F_SETFL, O_NONBLOCK);
    fcntl(ends[0], F_SETFD, FD_CLOEXEC);
    fcntl(ends[1], F_SETFD, FD_CLOEXEC);

    Job *job = calloc(1, sizeof *job);
    char *script = strndup((const char *)bytes, length);
    int error = job && script ? spawn(job, script, ends[1], merge) : ENOMEM;
    free(script);
    close(ends[1]);
    if (error) {
        close(ends[0]);
        free(job);
        return error;
    }

    job->id = id;
    job->fd = ends[0];
    job->next = jobs;
    jobs = job;
    error = change((uintptr_t)job->fd, EVFILT_READ, EV_ADD, 0, 0, id);
    if (!error) error = change((uintptr_t)job->pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, id);
    if (!error) error = change(id, EVFILT_TIMER, EV_ADD | EV_ONESHOT, 0, (int64_t)timeout_ms, id);
    if (error) {
        end(job);
        free(job);
        return error;
    }
    kill(job->pid, SIGCONT);
    return 0;
}

static Job *find(uint32_t id) {
    for (Job *job = jobs; job; job = job->next) {
        if (job->id == id) return job;
    }
    return NULL;
}

/// Kills a job, which then never returns a result.
void sbar_shell_cancel(uint32_t id) {
    Job *job = find(id);
    if (!job) return;
    end(job);
    free(job);
}

/// Takes the next result. Its kind is 0 when there is none.
void sbar_shell_next(Result *result) {
    *result = (Result){0};
    struct kevent event;
    struct timespec now = {0};
    while (kevent(queue, NULL, 0, &event, 1, &now) > 0) {
        Job *job = find((uint32_t)(uintptr_t)event.udata);
        if (!job) continue;
        uint32_t kind = event.filter == EVFILT_TIMER ? RESULT_TIMED_OUT
            : !drain(job) ? RESULT_TOO_LONG
            : event.filter == EVFILT_PROC ? RESULT_EXITED : RESULT_NONE;
        if (kind == RESULT_NONE) continue;

        int status = end(job);
        free(finished);
        finished = job;
        *result = (Result){
            .job = job->id, .kind = kind,
            .code = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status),
            .length = kind == RESULT_EXITED ? (uint32_t)job->length : 0,
        };
        return;
    }
}

/// Copies the output of the job last returned by `sbar_shell_next`.
void sbar_shell_output(uint8_t *out, size_t capacity) {
    if (!finished) return;
    memcpy(out, finished->output, finished->length < capacity ? finished->length : capacity);
    free(finished);
    finished = NULL;
}

void sbar_shell_close(void) {
    while (jobs) sbar_shell_cancel(jobs->id);
    free(finished);
    finished = NULL;
    if (queue >= 0) close(queue);
    queue = -1;
}
