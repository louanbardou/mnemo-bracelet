/* Tiny launcher so that Full Disk Access can be given to this app only, not to every Python script.
   It runs one fixed script and passes no argument through. It does not check that script, the files next to it
   or the interpreter: whoever can change them gets this app's access (see README.md).
   Both paths are fixed at build time:
     -DMNEMO_PYTHON='"/path/to/python3"'
     -DMNEMO_SCRIPT='"/path/to/MnemoLife/app/export.py"'   (a relative path starts at the user's home folder) */
#include <pwd.h>
#include <spawn.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#ifndef MNEMO_PYTHON
#define MNEMO_PYTHON "/Applications/Xcode.app/Contents/Developer/usr/bin/python3"
#endif
#ifndef MNEMO_SCRIPT
#define MNEMO_SCRIPT "Library/Application Support/MnemoLife/app/export.py"
#endif
int main(void) {
    char script[1024], home_var[1100];
    struct passwd *user = getpwuid(getuid()); /* never from the environment */
    if (!user) return 1;
    const char *home = user->pw_dir;
    snprintf(home_var, sizeof home_var, "HOME=%s", home);
    /* a fixed environment: nothing is inherited from whoever starts the app */
    char *environment[] = {home_var, "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8", NULL};
    if (MNEMO_SCRIPT[0] == '/') snprintf(script, sizeof script, "%s", MNEMO_SCRIPT);
    else snprintf(script, sizeof script, "%s/%s", home, MNEMO_SCRIPT);
    char *args[] = {MNEMO_PYTHON, "-I", "-B", "-c",
                    "import sys,runpy;p=sys.argv[1];sys.path.insert(0,p.rsplit('/',1)[0]);sys.argv=[p];runpy.run_path(p,run_name='__main__')",
                    script, NULL};
    pid_t child;
    int status = 1;
    if (posix_spawn(&child, args[0], NULL, NULL, args, environment) != 0) return 1;
    waitpid(child, &status, 0);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}
