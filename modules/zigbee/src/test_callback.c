#include <setjmp.h>
#include <signal.h>
#include <stdlib.h>

#ifndef _WIN32
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

/* Capture an expected Zig panic without aborting the test runner. */
int microzig_zigbee_test_expect_abort(void (*func)(void *), void *context,
                                    const char *message, const char *before)
{
    int output[2];
    if (pipe(output) != 0) return -1;
    pid_t child = fork();
    if (child == 0) {
        close(output[0]);
        if (dup2(output[1], STDERR_FILENO) < 0) _exit(1);
        close(output[1]);
        func(context);
        _exit(0);
    }

    close(output[1]);
    FILE *stderr_stream = child < 0 ? NULL : fdopen(output[0], "r");
    int matched = 0;
    int ready = before == NULL;
    if (stderr_stream) {
        char line[512];
        while (fgets(line, sizeof(line), stderr_stream)) {
            if (strstr(line, message)) {
                matched = ready;
                break;
            }
            if (before && strstr(line, before)) ready = 1;
        }
        /* Drain the stack trace so the child can exit with SIGABRT. */
        while (fgets(line, sizeof(line), stderr_stream)) {}
        fclose(stderr_stream);
    } else {
        close(output[0]);
    }
    if (child < 0) return -1;

    pid_t result;
    int status;
    do {
        result = waitpid(child, &status, 0);
    } while (result < 0 && errno == EINTR);
    return result == child && matched && WIFSIGNALED(status) && WTERMSIG(status) == SIGABRT;
}
#endif

extern void ezb_tasklet_signal_pending(void);
static jmp_buf fatal_return;

int microzig_zigbee_test_catch_fatal(void (*func)(void))
{
    if (setjmp(fatal_return)) return 1;
    func();
    return 0;
}

_Noreturn void microzig_zigbee_test_fatal(void)
{
    longjmp(fatal_return, 1);
}

static void interrupt_handler(int signal_number)
{
    (void)signal_number;
    ezb_tasklet_signal_pending();
}

int microzig_zigbee_test_interrupt(void)
{
    void (*previous)(int) = signal(SIGINT, interrupt_handler);
    if (previous == SIG_ERR) return -1;
    int status = raise(SIGINT);
    if (signal(SIGINT, previous) == SIG_ERR) return -1;
    return status;
}
