#include <stdbool.h>
#include <setjmp.h>
#include <stdlib.h>

/* Catch a noreturn host test hook without terminating the test runner. */
static _Thread_local jmp_buf fatal_target;
static _Thread_local bool fatal_armed;
static _Thread_local int fatal_cause;

int microzig_test_catch_fatal(void (*run)(void *), void *context)
{
    if (setjmp(fatal_target) == 0) {
        fatal_cause = 0;
        fatal_armed = true;
        run(context);
    }
    fatal_armed = false;
    return fatal_cause;
}

_Noreturn void microzig_test_fatal(int cause)
{
    if (!fatal_armed) abort();
    fatal_cause = cause;
    longjmp(fatal_target, 1);
}

#include <errno.h>
#include <sys/wait.h>
#include <unistd.h>

/* Terminate the node after a fatal without finalizing it or touching flash. */
int microzig_test_child(void (*run)(void *), void *context)
{
    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        run(context);
        _exit(0);
    }

    int status;
    pid_t result;
    do {
        result = waitpid(pid, &status, 0);
    } while (result < 0 && errno == EINTR);
    return result == pid && WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}
