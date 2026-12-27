/* A second process for second_process.goose. Linux and macOS. */
#include <stdint.h>
#include <sys/wait.h>
#include <unistd.h>

int64_t test_fork(void) { return fork(); }

/* Child pid's exit status, or -1. */
int32_t test_exit_of(int64_t pid) {
    int status = 0;
    if (waitpid((pid_t)pid, &status, 0) < 0 || !WIFEXITED(status)) return -1;
    return WEXITSTATUS(status);
}
