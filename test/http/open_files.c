/* open_files.goose's start: sets RLIMIT_NOFILE's soft and hard limits, which
   an unprivileged process may lower. -38, ENOSYS, on Windows, which has
   none. */
#include <stdint.h>
#ifdef _WIN32
int32_t test_limit_open_files(int64_t soft, int64_t hard) {
    (void)soft, (void)hard;
    return -38;
}
#else
#include <errno.h>
#include <sys/resource.h>
int32_t test_limit_open_files(int64_t soft, int64_t hard) {
    struct rlimit l = { (rlim_t)soft, (rlim_t)hard };
    return setrlimit(RLIMIT_NOFILE, &l) < 0 ? -errno : 0;
}
#endif
