#include <errno.h>
#include <libgen.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/*
 * Self-locating Mach-O launcher for relocatable Nix closures on macOS.
 * Reads an adjacent sidecar file `.<basename>.reloc` containing key=value lines:
 *   mode=bin|script
 *   target=<path relative to launcher directory>
 *   interp=<interpreter path relative to launcher directory>   (script mode)
 *   interp_arg=<optional single arg for interpreter>          (script mode)
 *   lib_dir=<relative dir for DYLD_LIBRARY_PATH>              (optional)
 */

static void trim_newline(char *s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\n' || s[n - 1] == '\r')) {
        s[--n] = '\0';
    }
}

static int resolve_rel(const char *base_dir, const char *rel, char *out, size_t out_sz) {
    char joined[PATH_MAX];
    if (rel[0] == '/') {
        snprintf(joined, sizeof(joined), "%s", rel);
    } else {
        snprintf(joined, sizeof(joined), "%s/%s", base_dir, rel);
    }
    if (realpath(joined, out) != NULL) {
        return 0;
    }
    snprintf(out, out_sz, "%s", joined);
    return 0;
}

int main(int argc, char *argv[]) {
    char raw_exe[PATH_MAX];
    uint32_t sz = sizeof(raw_exe);
    if (_NSGetExecutablePath(raw_exe, &sz) != 0) {
        fprintf(stderr, "reloc-launcher: _NSGetExecutablePath failed\n");
        return 127;
    }

    char resolved_exe[PATH_MAX];
    if (realpath(raw_exe, resolved_exe) == NULL) {
        snprintf(resolved_exe, sizeof(resolved_exe), "%s", raw_exe);
    }

    char dir_buf[PATH_MAX];
    char base_buf[PATH_MAX];
    snprintf(dir_buf, sizeof(dir_buf), "%s", resolved_exe);
    snprintf(base_buf, sizeof(base_buf), "%s", resolved_exe);
    const char *exe_dir = dirname(dir_buf);
    const char *exe_base = basename(base_buf);

    char cfg_path[PATH_MAX];
    snprintf(cfg_path, sizeof(cfg_path), "%s/.%s.reloc", exe_dir, exe_base);

    FILE *fp = fopen(cfg_path, "r");
    if (!fp) {
        fprintf(stderr, "reloc-launcher: cannot open config %s: %s\n", cfg_path, strerror(errno));
        return 127;
    }

    char mode[32] = "bin";
    char target_rel[PATH_MAX] = "";
    char interp_rel[PATH_MAX] = "";
    char interp_arg[PATH_MAX] = "";
    char lib_dir_rel[PATH_MAX] = "";

    char line[PATH_MAX + 64];
    while (fgets(line, sizeof(line), fp)) {
        trim_newline(line);
        if (strncmp(line, "mode=", 5) == 0) {
            snprintf(mode, sizeof(mode), "%s", line + 5);
        } else if (strncmp(line, "target=", 7) == 0) {
            snprintf(target_rel, sizeof(target_rel), "%s", line + 7);
        } else if (strncmp(line, "interp=", 7) == 0) {
            snprintf(interp_rel, sizeof(interp_rel), "%s", line + 7);
        } else if (strncmp(line, "interp_arg=", 11) == 0) {
            snprintf(interp_arg, sizeof(interp_arg), "%s", line + 11);
        } else if (strncmp(line, "lib_dir=", 8) == 0) {
            snprintf(lib_dir_rel, sizeof(lib_dir_rel), "%s", line + 8);
        }
    }
    fclose(fp);

    if (lib_dir_rel[0] != '\0') {
        char lib_dir_abs[PATH_MAX];
        resolve_rel(exe_dir, lib_dir_rel, lib_dir_abs, sizeof(lib_dir_abs));
        const char *existing = getenv("DYLD_LIBRARY_PATH");
        if (existing && existing[0] != '\0') {
            char merged[PATH_MAX * 2];
            snprintf(merged, sizeof(merged), "%s:%s", lib_dir_abs, existing);
            setenv("DYLD_LIBRARY_PATH", merged, 1);
        } else {
            setenv("DYLD_LIBRARY_PATH", lib_dir_abs, 1);
        }
    }

    char target_abs[PATH_MAX];
    resolve_rel(exe_dir, target_rel, target_abs, sizeof(target_abs));

    if (strcmp(mode, "script") == 0) {
        char interp_abs[PATH_MAX];
        resolve_rel(exe_dir, interp_rel, interp_abs, sizeof(interp_abs));

        int extra = (interp_arg[0] != '\0') ? 3 : 2;
        char **new_argv = calloc((size_t)(argc + extra + 1), sizeof(char *));
        if (!new_argv) return 127;

        int idx = 0;
        new_argv[idx++] = interp_abs;
        if (interp_arg[0] != '\0') {
            new_argv[idx++] = interp_arg;
        }
        new_argv[idx++] = target_abs;
        for (int i = 1; i < argc; i++) {
            new_argv[idx++] = argv[i];
        }
        new_argv[idx] = NULL;
        execv(interp_abs, new_argv);
        fprintf(stderr, "reloc-launcher: execv(%s) failed: %s\n", interp_abs, strerror(errno));
        return 127;
    } else {
        char **new_argv = calloc((size_t)(argc + 1), sizeof(char *));
        if (!new_argv) return 127;
        /* Preserve caller's argv[0] while executing the real hidden binary */
        new_argv[0] = argv[0];
        for (int i = 1; i < argc; i++) {
            new_argv[i] = argv[i];
        }
        new_argv[argc] = NULL;
        execv(target_abs, new_argv);
        fprintf(stderr, "reloc-launcher: execv(%s) failed: %s\n", target_abs, strerror(errno));
        return 127;
    }
}
