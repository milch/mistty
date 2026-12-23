#include <libgen.h>
#include <mach-o/dyld.h>
#include <limits.h>
#include <stdio.h>
#include <sysexits.h>
#include <unistd.h>

int main(void) {
    char path[PATH_MAX], daemon[PATH_MAX];
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) != 0) return EX_OSERR;
    int n = snprintf(daemon, sizeof(daemon), "%s/misttyd", dirname(path));
    if (n < 0 || n >= sizeof(daemon)) return EX_OSERR;
    execl(daemon, daemon, "--agent", NULL);
    return EX_UNAVAILABLE;
}
