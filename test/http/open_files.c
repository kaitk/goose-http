/* open_files.goose's limits: sets RLIMIT_NOFILE's soft and hard limits,
   which an unprivileged process may lower, and reads the hard one. -38,
   ENOSYS, on Windows, which has none. */
#include <stdint.h>
#ifdef _WIN32
int32_t test_limit_open_files(int64_t soft, int64_t hard) {
    (void)soft, (void)hard;
    return -38;
}
int64_t test_hard_open_files(void) {
    return -38;
}
#else
#include <errno.h>
#include <sys/resource.h>
int32_t test_limit_open_files(int64_t soft, int64_t hard) {
    struct rlimit l = { (rlim_t)soft, (rlim_t)hard };
    return setrlimit(RLIMIT_NOFILE, &l) < 0 ? -errno : 0;
}
int64_t test_hard_open_files(void) {
    struct rlimit l;
    if (getrlimit(RLIMIT_NOFILE, &l) < 0) return -errno;
    return l.rlim_max == RLIM_INFINITY || l.rlim_max > INT64_MAX ? INT64_MAX : (int64_t)l.rlim_max;
}
#endif
