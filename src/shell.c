// Runs shell commands and plugins without blocking. Everything one can do next (write, read, exit or run
// out of time) arrives on one kqueue, so the main loop watches a single descriptor. The ends of the requests
// in web.m arrive there too.
#include "shell.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

enum { OUTPUT_LIMIT = 65536, WAITING_LIMIT = 32 };
enum { RESULT_NONE, RESULT_EXITED, RESULT_TIMED_OUT, RESULT_TOO_LONG, RESULT_WROTE, RESULT_UNFINISHED };

/// Matches `ShellResult` in shell.blood.
typedef struct { uint32_t job, kind; int32_t code; uint32_t length; } Result;

/// Bytes waiting for a plugin to read them.
typedef struct Message { struct Message *next; size_t length, sent; uint8_t bytes[]; } Message;

typedef struct Job {
    uint32_t id;
    pid_t pid;
    int fd;
    size_t length;
    struct Job *next;
    /// A plugin reports each batch of lines as it writes them, and reads messages from `input`.
    bool plugin;
    int input;
    Message *waiting;
    /// Set once a plugin has exited, with how much more to read of what it left behind.
    bool exited;
    size_t left;
    // One spare byte tells output at the limit from output over it, and fits the newline of a plugin's
    // longest line.
    char output[OUTPUT_LIMIT + 1];
} Job;

/// A request that has ended, waiting to be reported.
typedef struct Fetched { struct Fetched *next; Result result; uint8_t bytes[]; } Fetched;

static int queue = -1;
static Job *jobs;
static Fetched *fetched;
/// The output of the result last returned by `sbar_shell_next`, kept for `sbar_shell_output`.
static char reported[OUTPUT_LIMIT + 1];
static size_t reported_length;

static int change(uintptr_t ident, int16_t filter, uint16_t flags, uint32_t notes, int64_t data, uint32_t id) {
    struct kevent event;
    EV_SET(&event, ident, filter, flags, notes, data, (void *)(uintptr_t)id);
    return kevent(queue, &event, 1, NULL, 0, NULL) < 0 ? errno : 0;
}

static void close_input(Job *job) {
    if (job->input >= 0) close(job->input);
    job->input = -1;
    while (job->waiting) {
        Message *message = job->waiting;
        job->waiting = message->next;
        free(message);
    }
}

/// Kills what is left of the job's process group and frees it. Returns its exit code.
static int end(Job *job) {
    for (Job **at = &jobs; *at; at = &(*at)->next) {
        if (*at != job) continue;
        *at = job->next;
        break;
    }
    change(job->id, EVFILT_TIMER, EV_DELETE, 0, 0, 0);
    change((uintptr_t)job->pid, EVFILT_PROC, EV_DELETE, 0, 0, 0);
    if (job->fd >= 0) close(job->fd);
    close_input(job);
    // Until it is reaped, the shell keeps its id from being reused for another group.
    kill(-job->pid, SIGKILL);
    int status = 0;
    while (waitpid(job->pid, &status, 0) < 0 && errno == EINTR) {}
    free(job);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

static void report(const Job *job, size_t length) {
    memcpy(reported, job->output, length);
    reported_length = length;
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
    if (queue < 0) return -1;
    fcntl(queue, F_SETFD, FD_CLOEXEC);
    // Triggered by `sbar_shell_fetched`.
    change(0, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, 0);
    return queue;
}

/// Starts `arguments` in a process group of its own. Without a `reader` its input is empty.
static int spawn(Job *job, char *const arguments[], int reader, int writer, bool merge) {
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attributes);
    if (reader >= 0) posix_spawn_file_actions_adddup2(&actions, reader, STDIN_FILENO);
    else posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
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
    int error = posix_spawn(&job->pid, arguments[0], &actions, &attributes, arguments, environ);
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    return error;
}

static int open_pipe(int ends[2]) {
    if (pipe(ends)) {
        ends[0] = ends[1] = -1;
        return errno;
    }
    for (int i = 0; i < 2; i++) fcntl(ends[i], F_SETFD, FD_CLOEXEC);
    return 0;
}

/// Starts a job. Without a time limit it is a plugin. Returns 0 or an errno.
static int start(uint32_t id, char *const arguments[], bool merge, uint64_t timeout_ms) {
    Job *job = calloc(1, sizeof *job);
    if (!job) return ENOMEM;
    job->id = id;
    job->plugin = !timeout_ms;

    int output[2] = {-1, -1}, input[2] = {-1, -1};
    int error = open_pipe(output);
    if (!error && job->plugin) error = open_pipe(input);
    if (!error) error = spawn(job, arguments, input[0], output[1], merge);
    if (output[1] >= 0) close(output[1]);
    if (input[0] >= 0) close(input[0]);
    job->fd = output[0];
    job->input = input[1];
    if (error) {
        if (job->fd >= 0) close(job->fd);
        close_input(job);
        free(job);
        return error;
    }

    job->next = jobs;
    jobs = job;
    fcntl(job->fd, F_SETFL, O_NONBLOCK);
    if (job->plugin) {
        fcntl(job->input, F_SETFL, O_NONBLOCK);
        fcntl(job->input, F_SETNOSIGPIPE, 1);
    }
    error = change((uintptr_t)job->fd, EVFILT_READ, EV_ADD, 0, 0, id);
    if (!error) error = change((uintptr_t)job->pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, id);
    if (!error && timeout_ms) error = change(id, EVFILT_TIMER, EV_ADD | EV_ONESHOT, 0, (int64_t)timeout_ms, id);
    if (error) {
        end(job);
        return error;
    }
    kill(job->pid, SIGCONT);
    return 0;
}

/// Runs a script with `/bin/sh -c`. Returns 0 or an errno.
int32_t sbar_shell_run(uint32_t id, const uint8_t *bytes, size_t length, int32_t merge, uint64_t timeout_ms) {
    char *script = strndup((const char *)bytes, length);
    if (!script) return ENOMEM;
    int error = start(id, (char *[]){"/bin/sh", "-c", script, NULL}, merge, timeout_ms ? timeout_ms : 1);
    free(script);
    return error;
}

/// Starts a plugin from the path of its executable and its arguments, each ending in a zero byte.
/// Returns 0 or an errno.
int32_t sbar_shell_start(uint32_t id, const uint8_t *bytes, size_t length) {
    size_t count = 0;
    for (size_t i = 0; i < length; i++) count += !bytes[i];
    if (!count || bytes[length - 1]) return EINVAL;
    char *words = malloc(length);
    char **arguments = calloc(count + 1, sizeof *arguments);
    int error = ENOMEM;
    if (words && arguments) {
        memcpy(words, bytes, length);
        size_t at = 0;
        for (size_t i = 0; i < count; i++) {
            arguments[i] = words + at;
            at += strlen(words + at) + 1;
        }
        error = start(id, arguments, false, 0);
    }
    free(arguments);
    free(words);
    return error;
}

static Job *find(uint32_t id) {
    for (Job *job = jobs; job; job = job->next) {
        if (job->id == id) return job;
    }
    return NULL;
}

/// Writes what the plugin has room for, and asks to hear when it has room for the rest.
static void flush(Job *job) {
    while (job->waiting) {
        Message *message = job->waiting;
        ssize_t count = write(job->input, message->bytes + message->sent, message->length - message->sent);
        if (count < 0 && errno == EINTR) continue;
        if (count < 0 && errno == EAGAIN) {
            if (change((uintptr_t)job->input, EVFILT_WRITE, EV_ADD | EV_ONESHOT, 0, 0, job->id)) close_input(job);
            return;
        }
        if (count < 0) {
            // It closed its input, which it may do while still writing output.
            close_input(job);
            return;
        }
        message->sent += (size_t)count;
        if (message->sent < message->length) continue;
        job->waiting = message->next;
        free(message);
    }
}

/// Sends bytes to a plugin, or drops them while it has too many messages left to read.
void sbar_shell_write(uint32_t id, const uint8_t *bytes, size_t length) {
    Job *job = find(id);
    if (!job || job->input < 0) return;
    size_t count = 0;
    Message **last = &job->waiting;
    for (; *last; last = &(*last)->next) count++;
    if (count >= WAITING_LIMIT) return;
    Message *message = malloc(sizeof *message + length);
    if (!message) return;
    *message = (Message){.length = length};
    memcpy(message->bytes, bytes, length);
    *last = message;
    if (!count) flush(job);
}

void sbar_shell_fetched(uint32_t id, int32_t code, const uint8_t *bytes, size_t length) {
    bool too_long = length > OUTPUT_LIMIT;
    if (too_long) length = 0;
    Fetched *each = malloc(sizeof *each + length);
    if (!each) return;
    *each = (Fetched){.result = {
        .job = id, .kind = too_long ? RESULT_TOO_LONG : RESULT_EXITED, .code = code, .length = (uint32_t)length,
    }};
    if (length) memcpy(each->bytes, bytes, length);
    Fetched **last = &fetched;
    while (*last) last = &(*last)->next;
    *last = each;
    change(0, EVFILT_USER, 0, NOTE_TRIGGER, 0, 0);
}

/// Kills a job or stops a request, which then never returns a result.
void sbar_shell_cancel(uint32_t id) {
    Job *job = find(id);
    if (job) end(job);
    sbar_web_cancel(id);
    for (Fetched **at = &fetched; *at; at = &(*at)->next) {
        Fetched *each = *at;
        if (each->result.job != id) continue;
        *at = each->next;
        free(each);
        return;
    }
}

/// Reads what a plugin wrote. Returns whether that makes a result, as it always does after an exit.
static bool advance(Job *job, Result *result) {
    while (job->fd >= 0) {
        size_t space = sizeof job->output - job->length;
        if (job->exited && job->left < space) space = job->left;
        if (!space) break;
        ssize_t count = read(job->fd, job->output + job->length, space);
        if (count > 0) {
            job->length += (size_t)count;
            if (job->exited) job->left -= (size_t)count;
        } else if (count < 0 && errno == EINTR) {
            continue;
        } else if (count < 0 && errno == EAGAIN) {
            break;
        } else {
            close(job->fd);
            job->fd = -1;
        }
    }

    size_t lines = job->length;
    while (lines && job->output[lines - 1] != '\n') lines--;
    if (lines) {
        report(job, lines);
        job->length -= lines;
        memmove(job->output, job->output + lines, job->length);
        *result = (Result){.job = job->id, .kind = RESULT_WROTE, .length = (uint32_t)lines};
        return true;
    }
    bool too_long = job->length > OUTPUT_LIMIT;
    if (!too_long && !job->exited) return false;
    *result = (Result){.job = job->id, .kind = too_long ? RESULT_TOO_LONG : job->length ? RESULT_UNFINISHED : RESULT_EXITED};
    result->code = end(job);
    return true;
}

/// Takes the next result. Its kind is 0 when there is none.
void sbar_shell_next(Result *result) {
    *result = (Result){0};
    reported_length = 0;
    if (fetched) {
        Fetched *first = fetched;
        fetched = first->next;
        *result = first->result;
        reported_length = result->length;
        memcpy(reported, first->bytes, reported_length);
        free(first);
        return;
    }
    // What an exited plugin left takes several results to report, with no further event.
    for (Job *job = jobs; job; job = job->next) {
        if (!job->exited) continue;
        advance(job, result);
        return;
    }
    struct kevent event;
    struct timespec now = {0};
    while (kevent(queue, NULL, 0, &event, 1, &now) > 0) {
        Job *job = find((uint32_t)(uintptr_t)event.udata);
        if (!job) continue;
        if (job->plugin) {
            if (event.filter == EVFILT_WRITE) {
                flush(job);
                continue;
            }
            if (event.filter == EVFILT_PROC) {
                job->exited = true;
                // It cannot have left more than this, but what it started may write forever.
                job->left = OUTPUT_LIMIT;
            }
            if (advance(job, result)) return;
            continue;
        }
        uint32_t kind = event.filter == EVFILT_TIMER ? RESULT_TIMED_OUT
            : !drain(job) ? RESULT_TOO_LONG
            : event.filter == EVFILT_PROC ? RESULT_EXITED : RESULT_NONE;
        if (kind == RESULT_NONE) continue;

        if (kind == RESULT_EXITED) report(job, job->length);
        *result = (Result){.job = job->id, .kind = kind, .length = (uint32_t)reported_length};
        result->code = end(job);
        return;
    }
}

/// Copies the output of the result last returned by `sbar_shell_next`.
void sbar_shell_output(uint8_t *out, size_t capacity) {
    memcpy(out, reported, reported_length < capacity ? reported_length : capacity);
}

void sbar_shell_close(void) {
    while (jobs) end(jobs);
    sbar_web_close();
    while (fetched) {
        Fetched *first = fetched;
        fetched = first->next;
        free(first);
    }
    if (queue >= 0) close(queue);
    queue = -1;
}
