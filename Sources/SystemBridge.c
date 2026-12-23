#include "QuietBar-Bridging-Header.h"

#include <libproc.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc_info.h>
#include <unistd.h>

extern int sandbox_check(pid_t pid, const char *operation, int type, ...);

static const int kQBSandboxFilterPath = 1;
static const int kQBSandboxCheckNoReport = 0x40000000;

bool qb_sandbox_can_read(const char *path) {
    if (!path || path[0] == '\0') {
        return false;
    }
    int flags = kQBSandboxFilterPath | kQBSandboxCheckNoReport;
    return sandbox_check(getpid(), "file-read-data", flags, path) == 0;
}

bool qb_sandbox_can_write(const char *path) {
    if (!path || path[0] == '\0') {
        return false;
    }
    int flags = kQBSandboxFilterPath | kQBSandboxCheckNoReport;
    return sandbox_check(getpid(), "file-write-data", flags, path) == 0;
}

int32_t qb_terminate_user_daemon(const char *process_name, bool force_kill) {
    if (!process_name || process_name[0] == '\0') {
        return 0;
    }

    int estimated_count = proc_listallpids(NULL, 0);
    if (estimated_count <= 0) {
        return 0;
    }

    size_t capacity = (size_t)estimated_count + 128;
    pid_t *pids = (pid_t *)calloc(capacity, sizeof(pid_t));
    if (!pids) {
        return 0;
    }

    int count = proc_listallpids(pids, (int)(capacity * sizeof(pid_t)));
    if (count <= 0) {
        free(pids);
        return 0;
    }

    uid_t my_uid = getuid();
    int sig = force_kill ? SIGKILL : SIGTERM;
    int32_t signaled = 0;

    for (int i = 0; i < count; i++) {
        pid_t pid = pids[i];
        if (pid <= 0 || pid == getpid()) {
            continue;
        }
        struct proc_bsdinfo info;
        int ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, (int)sizeof(info));
        if (ret != (int)sizeof(info)) {
            continue;
        }
        if (info.pbi_uid != my_uid) {
            continue;
        }
        if (strncmp(info.pbi_name, process_name, sizeof(info.pbi_name)) == 0 ||
            strncmp(info.pbi_comm, process_name, sizeof(info.pbi_comm)) == 0) {
            if (kill(pid, sig) == 0) {
                signaled += 1;
            }
        }
    }

    free(pids);
    return signaled;
}
