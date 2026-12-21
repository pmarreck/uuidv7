/*
 * uuidv7: C CLI over the pure Zig UUIDv7 core, using only the C ABI in
 * uuidv7.h. This file owns all I/O (clock, OS randomness, the locked counter
 * state file, the daemon socket, argv/env, stdout/stderr); every decision about
 * bits, parsing, ordering and daemon retries is made by the core. Behavior
 * mirrors the portable LuaJIT CLI. Both use the same daemon protocol and state.
 */
#if defined(__linux__)
#define _GNU_SOURCE
#elif defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif

#include "uuidv7.h"
#include "uuidv7_daemon.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PROG "uuidv7"

#ifdef __wasi__
#include "uuidv7_browser.h"
#else
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <afunix.h>
#include <windows.h>
#include <bcrypt.h>
#include <shlobj.h>
#include <aclapi.h>
#include <fcntl.h>
#include <io.h>
#include <wchar.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#if defined(__linux__) || defined(__APPLE__)
#include <sys/random.h>
#endif
#endif

#define STATE_FILE "sequence"
#define MAX_STATE_PATH 1024

#if defined(__x86_64__) || defined(_M_X64)
#define ARCH "x86_64"
#elif defined(__aarch64__) || defined(_M_ARM64)
#define ARCH "aarch64"
#else
#define ARCH "unknown-arch"
#endif
#if defined(__linux__)
#define OS "linux"
#elif defined(__APPLE__)
#define OS "macos"
#elif defined(_WIN32)
#define OS "windows"
#else
#define OS "unknown-os"
#endif

static _Noreturn void die(const char *msg) {
	fputs(msg, stderr);
	exit(1);
}

/* ---- clock ---- */

/* Current wall-clock time in Unix epoch nanoseconds (100 ns ticks on Windows). */
int64_t uuidv7_now_ns(void) {
#ifdef _WIN32
	FILETIME ft;
	GetSystemTimePreciseAsFileTime(&ft);
	return uuidv7_filetime_to_unix_ns(((uint64_t)ft.dwHighDateTime << 32) | ft.dwLowDateTime);
#else
	struct timespec ts;
	if (clock_gettime(CLOCK_REALTIME, &ts) != 0) die(PROG ": clock_gettime(CLOCK_REALTIME) failed\n");
	return (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
#endif
}

/* ---- randomness ---- */

static int os_random(uint8_t *buf, size_t len) {
#ifdef _WIN32
	return BCryptGenRandom(NULL, buf, (ULONG)len, BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0;
#elif defined(__linux__)
	return getrandom(buf, len, 0) == (ssize_t)len;
#elif defined(__APPLE__)
	return getentropy(buf, len) == 0;
#else
	return 0;
#endif
}

#endif /* native platform */

/* 64 random bits for the counter seed; a loud, mute-able insecure fallback
 * (splitmix64 of the clock) only if the OS CSPRNG fails, as in the LuaJIT CLI. */
static uint64_t random_u64(int *insecure) {
	uint8_t b[8];
	if (os_random(b, sizeof b)) {
		uint64_t v = 0;
		for (size_t i = 0; i < sizeof b; i++) v = (v << 8) | b[i];
		return v;
	}
	if (insecure) *insecure = 1;
	if (!getenv("UUIDV7_SILENCE_INSECURE_RANDOM"))
		fputs("\x1b[31m" PROG " WARNING: no secure RNG available (the OS random source failed); "
			"falling back to a clock-seeded generator, which is NOT cryptographically secure. "
			"Set UUIDV7_SILENCE_INSECURE_RANDOM=1 to mute this warning.\x1b[0m\n", stderr);
	uint64_t z = (uint64_t)uuidv7_now_ns() + 0x9E3779B97F4A7C15ULL;
	z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
	z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
	return z ^ (z >> 31);
}

#ifndef __wasi__
/* ---- per-user state directory ---- */

static char *dup_str(const char *s) {
	char *p = malloc(strlen(s) + 1);
	if (!p) die(PROG ": out of memory\n");
	return strcpy(p, s);
}

/* Why uuidv7_state_dir() returned NULL. */
static char state_dir_why[MAX_STATE_PATH + 160];
#ifndef _WIN32
static char *remembered_state_dir(void);
#endif

/* The directory holding the counter file and the daemon socket, never found
 * through TMPDIR, HOME or XDG_* (those differ between shells, Nix dev shells,
 * cron and services): on Linux and macOS the unguessable /tmp/uuidv7-<uid>-<uuidv7>
 * remembered in the user's state home (remembered_state_dir), on Windows
 * <Local AppData>\Temp\uuidv7; $UUIDV7_STATE_DIR overrides it. Same lookup as
 * core.state_dir in the LuaJIT CLI. NULL (and state_dir_why) if there is none.
 * Caller frees. */
char *uuidv7_state_dir(void) {
	const char *o = getenv("UUIDV7_STATE_DIR");
	char buf[MAX_STATE_PATH];
	if (o && *o) {
		size_t ol = strlen(o);
		while (ol > 0 && (o[ol - 1] == '/' || o[ol - 1] == '\\')) ol--;
		if (ol == 0) return NULL;
		char *d = malloc(ol + 1);
		if (!d) die(PROG ": out of memory\n");
		memcpy(d, o, ol);
		d[ol] = 0;
		return d;
	}
#ifdef _WIN32
	char appdata[MAX_PATH];
	if (SHGetFolderPathA(NULL, CSIDL_LOCAL_APPDATA, NULL, 0, appdata) != S_OK) {
		snprintf(state_dir_why, sizeof state_dir_why, "no Local AppData folder found (set UUIDV7_STATE_DIR)");
		return NULL;
	}
	snprintf(buf, sizeof buf, "%s\\Temp\\uuidv7", appdata);
	char *d = malloc(strlen(buf) + 1);
	if (!d) die(PROG ": out of memory\n");
	return strcpy(d, buf);
#else
	(void)buf;
	return remembered_state_dir();
#endif
}

/* Create `dir` and its missing ancestors (0700 on POSIX; Windows directories
 * inherit the per-user Local AppData ACL). Existing directories are kept. */
void uuidv7_ensure_dir(const char *dir) {
	size_t len = strlen(dir);
	char *buf = malloc(len + 1);
	if (!buf) die(PROG ": out of memory\n");
	memcpy(buf, dir, len + 1);
	for (char *c = buf + 1; ; c++) {
		if (*c == '/' || *c == '\\' || *c == 0) {
			char saved = *c;
			*c = 0;
			if (!(c - buf == 2 && buf[1] == ':')) {
#ifdef _WIN32
				CreateDirectoryA(buf, NULL);
#else
				mkdir(buf, 0700);
#endif
			}
			*c = saved;
			if (saved == 0) break;
		}
	}
	free(buf);
}

#ifndef _WIN32
/* Recover a directory whose owner bits prevent a readable open. */
static int open_inaccessible_dir(const char *dir) {
#if defined(__linux__)
	int fd = open(dir, O_PATH | O_DIRECTORY | O_NOFOLLOW);
	if (fd < 0) return -1;
	struct stat st;
	int opened = -1;
	if (fstat(fd, &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == geteuid()) {
		/* An O_PATH fd pins the directory but cannot be used with fchmod. */
		if (fchmodat(fd, "", 0700, AT_EMPTY_PATH) == 0)
			opened = openat(fd, ".", O_RDONLY | O_DIRECTORY);
	}
	close(fd);
	return opened;
#elif defined(__APPLE__)
	/* macOS needs a pathname to repair mode 0000. Pin a parent whose entries
	 * other users cannot replace (including a sticky /tmp). */
	char *parent_path = dup_str(dir);
	char *slash = strrchr(parent_path, '/');
	const char *leaf = slash ? dir + (slash - parent_path) + 1 : dir;
	if (slash) *slash = 0;
	int parent = open(slash ? (*parent_path ? parent_path : "/") : ".", O_RDONLY | O_DIRECTORY);
	free(parent_path);
	if (parent < 0) return -1;
	struct stat st;
	int opened = -1;
	if (fstat(parent, &st) == 0 && (st.st_uid == 0 || st.st_uid == geteuid()) &&
		((st.st_mode & 022) == 0 || (st.st_mode & S_ISVTX)) &&
		fstatat(parent, leaf, &st, AT_SYMLINK_NOFOLLOW) == 0 &&
		S_ISDIR(st.st_mode) && st.st_uid == geteuid() &&
		fchmodat(parent, leaf, 0700, AT_SYMLINK_NOFOLLOW) == 0) {
		opened = openat(parent, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
	}
	close(parent);
	return opened;
#else
	(void)dir;
	return -1;
#endif
}

/* Open a real directory owned by the effective user. The fd anchors both the
 * mode repair and subsequent openat() calls. */
static int open_private_dir(const char *dir) {
	int fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
	if (fd < 0 && errno == ENOENT) {
		uuidv7_ensure_dir(dir);
		fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
	}
	if (fd < 0 && errno == EACCES) fd = open_inaccessible_dir(dir);
	if (fd < 0) return -1;
	struct stat st;
	if (fstat(fd, &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == geteuid() &&
		((st.st_mode & 07777) == 0700 || fchmod(fd, 0700) == 0)) return fd;
	close(fd);
	return -1;
}

#define STATE_CREATE_ATTEMPTS 4
/* Verify an existing entry independently of the directory's current mode.
 * O_NONBLOCK lets us reject FIFOs without waiting on them. Retry transient
 * macOS ENOENT when creating a file concurrently. */
static int open_state_file(int dfd, const char *name, int flags) {
	int fd = -1;
	for (int attempt = 0; attempt < STATE_CREATE_ATTEMPTS; attempt++) {
		fd = openat(dfd, name, flags | O_NOFOLLOW | O_NONBLOCK, 0600);
		if (fd >= 0 || !(flags & O_CREAT) || errno != ENOENT) break;
	}
	if (fd < 0) return -1;
	struct stat st;
	if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
		st.st_nlink == 1 && (st.st_mode & 022) == 0) return fd;
	close(fd);
	return -1;
}

/* ---- the remembered state directory name (Linux, macOS) ---- */

#define STATE_POINTER "state-dir"
#define STATE_POINTER_TMP "state-dir.tmp"
#define STATE_POINTER_LOCK "state-dir.lock"

/* Where the state directory's name is remembered: $UUIDV7_STATE_HOME, else
 * ~/.local/state/uuidv7 with ~ from the account database (getpwuid), not $HOME.
 * NULL if there is no home directory. Caller frees. */
static char *state_home(void) {
	char buf[MAX_STATE_PATH];
	const char *override = getenv("UUIDV7_STATE_HOME");
	if (override && *override) snprintf(buf, sizeof buf, "%s", override);
	else {
		struct passwd *pw = getpwuid(geteuid());
		if (!pw || !pw->pw_dir || !*pw->pw_dir) return NULL;
		snprintf(buf, sizeof buf, "%s/.local/state/uuidv7", pw->pw_dir);
	}
	size_t len = strlen(buf);
	while (len > 1 && buf[len - 1] == '/') buf[--len] = 0;
	return dup_str(buf);
}

/* The remembered name into out, if it is exactly /tmp/uuidv7-<uid>-<32 lowercase
 * hex> (with an optional newline). Returns 1 if so. */
static int read_pointer(int hfd, char *out, size_t cap) {
	char text[128], prefix[64];
	int fd = open_state_file(hfd, STATE_POINTER, O_RDONLY);
	if (fd < 0) return 0;
	ssize_t n = read(fd, text, sizeof text - 1);
	close(fd);
	if (n <= 0) return 0;
	if (text[n - 1] == '\n') n--;
	text[n] = 0;
	int pl = snprintf(prefix, sizeof prefix, "/tmp/uuidv7-%lu-", (unsigned long)geteuid());
	if (n != pl + UUIDV7_COMPACT_LEN || strncmp(text, prefix, (size_t)pl) != 0) return 0;
	for (ssize_t i = pl; i < n; i++)
		if (!((text[i] >= '0' && text[i] <= '9') || (text[i] >= 'a' && text[i] <= 'f'))) return 0;
	if ((size_t)n >= cap) return 0;
	memcpy(out, text, (size_t)n + 1);
	return 1;
}

/* 1 if `path` is this user's directory (created if missing, as after a reboot);
 * 0 when something else is there: another user's directory, a symlink or a
 * file. Permissions are left to open_private_dir. */
static int claim_dir(const char *path) {
	struct stat st;
	int rc = lstat(path, &st);
	if (rc < 0 && errno == ENOENT) {
		mkdir(path, 0700);
		rc = lstat(path, &st);
	}
	return rc == 0 && S_ISDIR(st.st_mode) && st.st_uid == geteuid();
}

/* Remember `path` atomically: write a temporary file, then rename it into place. */
static int write_pointer(int hfd, const char *path) {
	int fd = open_state_file(hfd, STATE_POINTER_TMP, O_CREAT | O_WRONLY);
	if (fd < 0) return 0;
	size_t len = strlen(path);
	int ok = ftruncate(fd, 0) == 0 && write(fd, path, len) == (ssize_t)len && write(fd, "\n", 1) == 1;
	close(fd);
	return ok && renameat(hfd, STATE_POINTER_TMP, hfd, STATE_POINTER) == 0;
}

/* The unguessable state directory /tmp/uuidv7-<uid>-<uuidv7>, remembered in
 * state_home(). A new name is chosen, under flock and re-checked after locking so
 * concurrent first calls agree, when none is remembered or another user has taken
 * the remembered one. The UUIDv7 comes from a fresh counter through the C ABI: only
 * its random bits matter here. Same protocol as the LuaJIT CLI. */
static char *remembered_state_dir(void) {
	char dir[MAX_STATE_PATH];
	char *home = state_home();
	if (!home) {
		snprintf(state_dir_why, sizeof state_dir_why,
			"no home directory to remember the counter state directory in (set UUIDV7_STATE_DIR)");
		return NULL;
	}
	int hfd = open_private_dir(home);
	if (hfd < 0) {
		snprintf(state_dir_why, sizeof state_dir_why, "cannot use %s to remember the counter state directory "
			"(it must be a private directory owned by this user, with no symlinks)", home);
		free(home);
		return NULL;
	}
	if (read_pointer(hfd, dir, sizeof dir) && claim_dir(dir)) {
		close(hfd);
		free(home);
		return dup_str(dir);
	}
	int lfd = open_state_file(hfd, STATE_POINTER_LOCK, O_CREAT | O_RDWR);
	int found = 0;
	if (lfd >= 0 && flock(lfd, LOCK_EX) == 0) {
		found = read_pointer(hfd, dir, sizeof dir) && claim_dir(dir);
		for (int attempt = 0; !found && attempt < STATE_CREATE_ATTEMPTS; attempt++) {
			uuidv7_state st;
			uint8_t kind, used, bytes[UUIDV7_BYTES];
			char hex[UUIDV7_COMPACT_LEN + 1];
			size_t hex_len = 0;
			if (uuidv7_advance(NULL, uuidv7_now_ns(), 0, random_u64(NULL), &st, &kind, &used) != UUIDV7_OK ||
				uuidv7_encode(st.nanotime, st.counter, bytes, sizeof bytes) != UUIDV7_OK ||
				uuidv7_format(bytes, sizeof bytes, 0, hex, sizeof hex, &hex_len) != UUIDV7_OK) break;
			hex[hex_len] = 0;
			snprintf(dir, sizeof dir, "/tmp/uuidv7-%lu-%s", (unsigned long)geteuid(), hex);
			if (mkdir(dir, 0700) == 0) {
				found = write_pointer(hfd, dir);
				break;
			}
		}
		flock(lfd, LOCK_UN);
	}
	if (lfd >= 0) close(lfd);
	close(hfd);
	if (!found) {
		snprintf(state_dir_why, sizeof state_dir_why,
			"cannot choose a counter state directory in /tmp (remembered in %s)", home);
		free(home);
		return NULL;
	}
	free(home);
	return dup_str(dir);
}
#endif

/* ---- counter state: one exclusively locked file shared by all processes ---- */

void uuidv7_state_error(char *error, size_t capacity, const char *dir) {
	if (!dir) snprintf(error, capacity, "%s; no UUID generated, since it would not be ordered with other processes' UUIDs",
		state_dir_why[0] ? state_dir_why : "no counter state directory found (set UUIDV7_STATE_DIR)");
	else snprintf(error, capacity, "cannot use the counter state in %s (it must be a private directory "
		"owned by this user, with no symlinks); no UUID generated, since it would not be ordered "
		"with other processes' UUIDs", dir);
}

#endif

static int build_batch(uuidv7_state *state, int has_state, const struct uuidv7_request *request,
	char *output, struct uuidv7_batch_stats *stats) {
	for (size_t i = 0; i < request->count; i++) {
		uint8_t kind, used, bytes[UUIDV7_BYTES];
		uuidv7_state next;
		size_t len;
		int64_t current = request->explicit_time ? request->time : uuidv7_now_ns();
		const uuidv7_state *prior = has_state ? state : NULL;
		if (uuidv7_advance(prior, current, request->explicit_time, 0, &next, &kind, &used) != UUIDV7_OK) return 0;
		int insecure = 0;
		if (used && uuidv7_advance(prior, current, request->explicit_time, random_u64(&insecure),
			&next, &kind, &used) != UUIDV7_OK) return 0;
		if (uuidv7_encode(next.nanotime, next.counter, bytes, sizeof bytes) != UUIDV7_OK ||
			uuidv7_format(bytes, sizeof bytes, request->hyphens, output, UUIDV7_HYPHENATED_LEN, &len) != UUIDV7_OK) return 0;
		if (stats) {
			stats->same_ns += kind == UUIDV7_KIND_SAME_NS;
			stats->rollback += kind == UUIDV7_KIND_ROLLBACK;
			stats->ts_ahead += kind == UUIDV7_KIND_TS_AHEAD;
			stats->insecure_rng += (unsigned)insecure;
		}
		output[len] = '\n';
		output += len + 1;
		*state = next;
		has_state = 1;
	}
	return 1;
}

#ifndef __wasi__
#ifdef _WIN32
typedef HANDLE state_handle;
#define BAD_STATE INVALID_HANDLE_VALUE
static state_handle lock_state(const char *dir) {
	char path[MAX_STATE_PATH];
	if (snprintf(path, sizeof path, "%s/%s", dir, STATE_FILE) >= (int)sizeof path) return BAD_STATE;
	for (int attempt = 0; attempt < 2; attempt++) {
		if (attempt) uuidv7_ensure_dir(dir);
		HANDLE h = CreateFileA(path, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL,
			OPEN_ALWAYS, FILE_ATTRIBUTE_TEMPORARY, NULL);
		if (h == BAD_STATE) continue;
		OVERLAPPED ov = {0};
		if (LockFileEx(h, LOCKFILE_EXCLUSIVE_LOCK, 0, MAXDWORD, MAXDWORD, &ov)) return h;
		CloseHandle(h);
		break;
	}
	return BAD_STATE;
}
static void unlock_state(state_handle h) {
	OVERLAPPED ov = {0};
	UnlockFileEx(h, 0, MAXDWORD, MAXDWORD, &ov);
	CloseHandle(h);
}
static size_t read_state(state_handle h, char *text, size_t cap) {
	DWORD len = 0;
	return ReadFile(h, text, (DWORD)cap, &len, NULL) ? len : 0;
}
static int persist_state(state_handle h, const char *text, size_t len) {
	DWORD written = 0;
	return SetFilePointer(h, 0, NULL, FILE_BEGIN) == 0 &&
		WriteFile(h, text, (DWORD)len, &written, NULL) && written == len && SetEndOfFile(h);
}
#else
typedef int state_handle;
#define BAD_STATE (-1)
static state_handle lock_state(const char *dir) {
	int dfd = open_private_dir(dir);
	if (dfd < 0) return BAD_STATE;
	int fd = open_state_file(dfd, STATE_FILE, O_CREAT | O_RDWR);
	close(dfd);
	if (fd < 0) return BAD_STATE;
	if (flock(fd, LOCK_EX) == 0) return fd;
	close(fd);
	return BAD_STATE;
}
static void unlock_state(state_handle fd) {
	flock(fd, LOCK_UN);
	close(fd);
}
static size_t read_state(state_handle fd, char *text, size_t cap) {
	ssize_t len = pread(fd, text, cap, 0);
	return len > 0 ? (size_t)len : 0;
}
static int persist_state(state_handle fd, const char *text, size_t len) {
	return pwrite(fd, text, len, 0) == (ssize_t)len && ftruncate(fd, (off_t)len) == 0;
}
#endif

const char *uuidv7_batch(const char *dir, const struct uuidv7_request *request,
	char *output, struct uuidv7_batch_stats *stats) {
	uuidv7_state state;
	if (request->ephemeral)
		return build_batch(&state, 0, request, output, stats) ? NULL : "internal error encoding a UUID";
	state_handle handle = dir ? lock_state(dir) : BAD_STATE;
	if (handle == BAD_STATE) return "state";
	char text[UUIDV7_STATE_TEXT_MAX + 1];
	size_t len = read_state(handle, text, sizeof text);
	int has_state = uuidv7_state_decode(text, len, &state) == UUIDV7_OK;
	const char *error = NULL;
	if (!build_batch(&state, has_state, request, output, stats)) error = "internal error encoding a UUID";
	else if (request->count && (uuidv7_state_encode(&state, text, sizeof text, &len) != UUIDV7_OK ||
		!persist_state(handle, text, len))) error = "could not write counter state";
	unlock_state(handle);
	return error;
}

#endif

/* ---- output ---- */

static void emit_line(const char *s, size_t len) {
	fwrite(s, 1, len, stdout);
	fputc('\n', stdout);
	if (fflush(stdout) != 0 || ferror(stdout)) exit(1);
}

static void generate(int has_static, int64_t static_ns, int hyphens) {
	char text[UUIDV7_HYPHENATED_LEN + 1];
	struct uuidv7_request request = { .count = 1, .time = static_ns, .explicit_time = has_static, .hyphens = hyphens };
#ifdef __wasi__
	/* A command runs synchronously to completion. Only this page can access
	 * the counter, so the read, advance and write need no file lock. */
	uuidv7_state state;
	int prior = load_counter(&state, sizeof state);
	if (!build_batch(&state, prior, &request, text, NULL))
		die(PROG ": error: internal error encoding a UUID\n");
	save_counter(&state, sizeof state);
#else
	char *dir = uuidv7_state_dir();
	const char *why = uuidv7_batch(dir, &request, text, NULL);
	if (why) {
		char error[MAX_STATE_PATH + 256];
		if (!strcmp(why, "state")) {
			uuidv7_state_error(error, sizeof error, dir);
			why = error;
		}
		fprintf(stderr, PROG ": error: %s\n", why);
	}
	free(dir);
	if (why) exit(1);
#endif
	emit_line(text, hyphens ? UUIDV7_HYPHENATED_LEN : UUIDV7_COMPACT_LEN);
}

#ifndef __wasi__
/* ---- daemon client: route live generation to a running `uuidv7 --daemon` ---- */

#ifdef _WIN32
typedef SOCKET sock_t;
#define BAD_SOCK INVALID_SOCKET
#define sock_close closesocket
#define SHUT_WR SD_SEND
#else
typedef int sock_t;
#define BAD_SOCK (-1)
#define sock_close close
#endif
#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif
#define DAEMON_REPLY_MAX 4096

/* ---- small text files in the private state directory ---- */

/* Read up to cap-1 bytes of state-directory file `name` into buf (NUL-terminated).
 * Returns the length, or -1 when absent, unreadable or the directory is not private. */
static long read_state_text(const char *name, char *buf, size_t cap) {
	char *dir = uuidv7_state_dir();
	if (!dir) return -1;
	long n = -1;
#ifdef _WIN32
	char path[MAX_STATE_PATH];
	snprintf(path, sizeof path, "%s\\%s", dir, name);
	free(dir);
	FILE *f = fopen(path, "rb");
	if (!f) return -1;
	n = (long)fread(buf, 1, cap - 1, f);
	fclose(f);
#else
	int dfd = open_private_dir(dir);
	free(dir);
	if (dfd < 0) return -1;
	int fd = open_state_file(dfd, name, O_RDONLY);
	close(dfd);
	if (fd < 0) return -1;
	ssize_t r = read(fd, buf, cap - 1);
	close(fd);
	if (r < 0) return -1;
	n = (long)r;
#endif
	buf[n] = 0;
	return n;
}

/* Replace state-directory file `name` with `text`. Failure is ignored: the
 * refusal count it holds is advisory. */
static void write_state_text(const char *name, const char *text) {
	char *dir = uuidv7_state_dir();
	if (!dir) return;
	size_t len = strlen(text);
#ifdef _WIN32
	char path[MAX_STATE_PATH];
	uuidv7_ensure_dir(dir);
	snprintf(path, sizeof path, "%s\\%s", dir, name);
	free(dir);
	FILE *f = fopen(path, "wb");
	if (!f) return;
	fwrite(text, 1, len, f);
	fclose(f);
#else
	int dfd = open_private_dir(dir);
	free(dir);
	if (dfd < 0) return;
	int fd = open_state_file(dfd, name, O_CREAT | O_RDWR);
	close(dfd);
	if (fd < 0) return;
	if (ftruncate(fd, 0) != 0 || write(fd, text, len) != (ssize_t)len) { /* advisory */ }
	close(fd);
#endif
}

/* ---- daemon discovery ---- */

/* The per-user daemon socket in the private state directory. Verify an existing
 * socket's owner before connecting. Caller frees. */
static char *user_socket_path(void) {
	char *dir = uuidv7_state_dir();
	if (!dir) return NULL;
#ifndef _WIN32
	int dfd = open_private_dir(dir);
	if (dfd < 0) { free(dir); return NULL; }
	struct stat st;
	int rc = fstatat(dfd, "uuidv7.sock", &st, AT_SYMLINK_NOFOLLOW);
	int usable = rc == 0 ? S_ISSOCK(st.st_mode) && st.st_uid == geteuid() : errno == ENOENT;
	close(dfd);
	if (!usable) { free(dir); return NULL; }
#endif
	size_t dl = strlen(dir);
	char *p = realloc(dir, dl + sizeof "/uuidv7.sock");
	if (!p) die(PROG ": out of memory\n");
	strcpy(p + dl, "/uuidv7.sock");
	return p;
}

/* The installed system service's socket: $UUIDV7_SYSTEM_SOCK, else
 * /run/uuidv7/uuidv7.sock (Linux), /var/run/uuidv7/uuidv7.sock (macOS) or
 * %ProgramData%\uuidv7\uuidv7.sock (Windows). NULL if there is none. Caller frees. */
static char *system_socket_path(void) {
	const char *o = getenv("UUIDV7_SYSTEM_SOCK");
	if (o && *o) return dup_str(o);
#ifdef _WIN32
	char pd[MAX_PATH], buf[MAX_STATE_PATH];
	if (SHGetFolderPathA(NULL, CSIDL_COMMON_APPDATA, NULL, 0, pd) != S_OK) return NULL;
	snprintf(buf, sizeof buf, "%s\\uuidv7\\uuidv7.sock", pd);
	return dup_str(buf);
#elif defined(__APPLE__)
	return dup_str("/var/run/uuidv7/uuidv7.sock");
#else
	return dup_str("/run/uuidv7/uuidv7.sock");
#endif
}

static int path_exists(const char *path) {
#ifdef _WIN32
	return GetFileAttributesA(path) != INVALID_FILE_ATTRIBUTES;
#else
	return access(path, F_OK) == 0;
#endif
}

#ifdef _WIN32
/* Owned by LocalSystem, LocalService, NetworkService, Administrators or the
 * current user (the owner SID from GetNamedSecurityInfo)? */
static int win_trusted_owner(const char *path) {
	PSID owner = NULL;
	PSECURITY_DESCRIPTOR sd = NULL;
	if (GetNamedSecurityInfoA(path, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION, &owner, NULL, NULL, NULL, &sd) != ERROR_SUCCESS)
		return 0;
	int trusted = IsWellKnownSid(owner, WinLocalSystemSid) || IsWellKnownSid(owner, WinLocalServiceSid) ||
		IsWellKnownSid(owner, WinNetworkServiceSid) || IsWellKnownSid(owner, WinBuiltinAdministratorsSid);
	HANDLE tok;
	if (!trusted && OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &tok)) {
		union { TOKEN_USER user; unsigned char raw[256]; } info;
		DWORD got = 0;
		if (GetTokenInformation(tok, TokenUser, &info, sizeof info, &got)) trusted = EqualSid(owner, info.user.User.Sid);
		CloseHandle(tok);
	}
	LocalFree(sd);
	return trusted;
}
#endif

/* Whether a system socket at `path` can only have been placed by an
 * administrator, the service or this user; the same rule as core.trusted_socket
 * in the LuaJIT CLI. POSIX: its directory is a real directory (not a symlink)
 * owned by root or this user that group and other cannot write. Windows: the
 * directory and the socket file are owned by a system account, Administrators
 * or this user. On failure `why` says why. */
static int trusted_socket(const char *path, char *why, size_t why_cap) {
	char dir[MAX_STATE_PATH];
	const char *slash = strrchr(path, '/');
#ifdef _WIN32
	const char *bs = strrchr(path, '\\');
	if (!slash || (bs && bs > slash)) slash = bs;
#endif
	size_t dl = slash ? (size_t)(slash - path) : 0;
	if (dl == 0 || dl >= sizeof dir) { snprintf(why, why_cap, "it has no directory"); return 0; }
	memcpy(dir, path, dl);
	dir[dl] = 0;
#ifdef _WIN32
	if (!win_trusted_owner(dir)) {
		snprintf(why, why_cap, "its directory %s is not owned by an administrator, a system account or this user", dir);
		return 0;
	}
	if (!win_trusted_owner(path)) {
		snprintf(why, why_cap, "it is not owned by an administrator, a system account or this user");
		return 0;
	}
	return 1;
#else
	int fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
	if (fd < 0) { snprintf(why, why_cap, "its directory %s is not a real directory", dir); return 0; }
	struct stat st;
	int ok = fstat(fd, &st) == 0 && S_ISDIR(st.st_mode) && (st.st_uid == 0 || st.st_uid == geteuid()) &&
		(st.st_mode & 022) == 0;
	close(fd);
	if (!ok) snprintf(why, why_cap, "its directory %s is not owned by root or this user, or group or other can write it", dir);
	return ok;
#endif
}

enum sock_kind { SOCK_ENV, SOCK_SYSTEM, SOCK_USER };

/* Which daemon socket to use, in discovery order: $UUIDV7_SOCK; the system
 * service's socket when its file exists and it is trusted; else the per-user
 * daemon socket. Warns on stderr about a system socket it ignores. NULL when
 * there is none. Caller frees. */
static char *resolve_socket(enum sock_kind *kind) {
	const char *env = getenv("UUIDV7_SOCK");
	if (env) { *kind = SOCK_ENV; return dup_str(env); }
	char *sys = system_socket_path();
	if (sys && path_exists(sys)) {
		char why[MAX_STATE_PATH + 128];
		if (trusted_socket(sys, why, sizeof why)) { *kind = SOCK_SYSTEM; return sys; }
		fprintf(stderr, PROG ": ignoring the system socket at %s: %s\n", sys, why);
	}
	free(sys);
	*kind = SOCK_USER;
	return user_socket_path();
}

#define REFUSALS_FILE "service_refusals"
#define EXIT_TEMPFAIL 75   /* sysexits EX_TEMPFAIL: try again later */

/* A trusted system socket file refused the connection: the service crashed and
 * its manager is restarting it. Count the refusal and exit; never generate
 * locally or use the per-user daemon, since other processes draw from the service. */
static _Noreturn void service_refused(const char *path) {
	char prior[32];
	long n = read_state_text(REFUSALS_FILE, prior, sizeof prior);
	uint32_t count;
	uint8_t action;
	if (uuidv7_service_refusal(prior, n > 0 ? (size_t)n : 0, &count, &action) != UUIDV7_OK)
		die(PROG ": internal error in the service refusal policy\n");
	char text[16];
	snprintf(text, sizeof text, "%lu", (unsigned long)count);
	write_state_text(REFUSALS_FILE, text);
	if (action == UUIDV7_SERVICE_TRY_AGAIN) {
		fprintf(stderr, PROG ": no service on this request, restarting; please try again (the system service at %s "
			"refused the connection; refusal %lu of %d)\n", path, (unsigned long)count, UUIDV7_SERVICE_RESTARTS);
		exit(EXIT_TEMPFAIL);
	}
	fprintf(stderr, PROG ": the system service at %s is not running: it refused %lu requests in a row, more than "
		"the %d restarts allowed. Have an administrator restart or uninstall it.\n",
		path, (unsigned long)count, UUIDV7_SERVICE_RESTARTS);
	exit(1);
}

/* The system service accepted a connection: clear a nonzero refusal count. */
static void service_reachable(void) {
	char prior[32];
	long n = read_state_text(REFUSALS_FILE, prior, sizeof prior);
	if (n > 0 && strcmp(prior, "0") != 0) write_state_text(REFUSALS_FILE, "0");
}

/* One request on a fresh connection: send `line` plus a newline, half-close,
 * then read the whole reply (anything past `cap` bytes is discarded). Returns 0
 * when no daemon accepts the connection, else 1 with the reply in `reply`. */
static int daemon_oneshot(const char *path, const char *line, size_t line_len,
	char *reply, size_t cap, size_t *reply_len, FILE *stream) {
	struct sockaddr_un addr;
	memset(&addr, 0, sizeof addr);
	addr.sun_family = AF_UNIX;
	if (strlen(path) >= sizeof addr.sun_path) return 0;
	strcpy(addr.sun_path, path);
	sock_t s = socket(AF_UNIX, SOCK_STREAM, 0);
	if (s == BAD_SOCK) return 0;
#ifdef SO_NOSIGPIPE
	int one = 1;
	setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
	if (connect(s, (const struct sockaddr *)&addr, sizeof addr) != 0) {
		sock_close(s);
		return 0;
	}
	for (size_t sent = 0; sent < line_len;) {
		int n = (int)send(s, line + sent, (int)(line_len - sent > 65536 ? 65536 : line_len - sent), MSG_NOSIGNAL);
		if (n <= 0) break;
		sent += (size_t)n;
	}
	(void)send(s, "\n", 1, MSG_NOSIGNAL);
	shutdown(s, SHUT_WR);
	size_t got = 0;
	char sink[512];
	for (;;) {
		char *dst = got < cap ? reply + got : sink;
		size_t room = got < cap ? cap - got : sizeof sink;
		int n = (int)recv(s, dst, (int)room, 0);
		if (n <= 0) break;
		if (stream) fwrite(dst, 1, (size_t)n, stream);
		if (got < cap) got += (size_t)n;
	}
	sock_close(s);
	if (reply_len) *reply_len = got;
	return 1;
}

static void sleep_us(uint64_t us) {
	if (us == 0) return;
#ifdef _WIN32
	/* Sleep() has millisecond granularity: wait out short backoffs on the
	 * performance counter, as the LuaJIT client does. */
	if (us >= 2000) { Sleep((DWORD)(us / 1000)); return; }
	LARGE_INTEGER freq, t0, t;
	QueryPerformanceFrequency(&freq);
	QueryPerformanceCounter(&t0);
	int64_t ticks = (int64_t)(freq.QuadPart * (int64_t)us / 1000000);
	do { Sleep(0); QueryPerformanceCounter(&t); } while (t.QuadPart - t0.QuadPart < ticks);
#else
	struct timespec ts = { (time_t)(us / 1000000), (long)(us % 1000000) * 1000 };
	nanosleep(&ts, NULL);
#endif
}

/* Retry jitter in [0, 1): splitmix64 of the clock. Only de-synchronizes
 * competing clients, so it needs no cryptographic quality. */
static double jitter_unit(uint64_t *s) {
	uint64_t z = (*s += 0x9E3779B97F4A7C15ULL);
	z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
	z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
	return (double)((z ^ (z >> 31)) >> 11) * 0x1p-53;
}

static size_t env_text(const char *name, const char **out) {
	*out = getenv(name);
	return *out ? strlen(*out) : 0;
}

/* Serve a live request from a running daemon. Returns 0 when no daemon is
 * reachable (local generation is then correct); returns 1 after printing the
 * daemon's reply. A daemon that answers but will not serve within the retry
 * budget is an error: generating locally could sort out of order against the
 * daemon's stream, so this exits 1 instead of falling back. */
static int try_daemon(int hyphens) {
	if (getenv("UUIDV7_NO_DAEMON")) return 0;
	enum sock_kind kind;
	char *path = resolve_socket(&kind);
	if (!path) return 0;
#ifdef _WIN32
	WSADATA wsa;
	if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) { free(path); return 0; }
#endif
	const char *nr, *rt, *to;
	size_t nrl = env_text("UUIDV7_DAEMON_NO_RETRY", &nr);
	size_t rtl = env_text("UUIDV7_DAEMON_RETRIES", &rt);
	size_t tol = env_text("UUIDV7_DAEMON_RETRY_TIMEOUT_US", &to);
	uint32_t max_attempts;
	uint64_t timeout_us, seed = (uint64_t)uuidv7_now_ns();
	if (uuidv7_retry_attempts(nr, nrl, rt, rtl, &max_attempts) != UUIDV7_OK ||
		uuidv7_retry_timeout_us(to, tol, &timeout_us) != UUIDV7_OK)
		die(PROG ": internal error reading the daemon retry settings\n");
	uuidv7_retry r;
	uuidv7_retry_init(&r);
	char line[UUIDV7_RETRY_REQUEST_MAX], reply[DAEMON_REPLY_MAX];
	size_t line_len, reply_len;
	for (;;) {
		if (uuidv7_retry_request(&r, hyphens, line, sizeof line, &line_len) != UUIDV7_OK)
			die(PROG ": internal error building a daemon request\n");
		if (!daemon_oneshot(path, line, line_len, reply, sizeof reply, &reply_len, NULL)) {
			if (kind == SOCK_SYSTEM) service_refused(path);
			free(path);
			return 0;
		}
		if (kind == SOCK_SYSTEM && r.attempt == 1) service_reachable();
		if (uuidv7_reply_served(reply, reply_len) == 1) {
			free(path);
			fwrite(reply, 1, reply_len, stdout);
			if (fflush(stdout) != 0 || ferror(stdout)) exit(1);
			return 1;
		}
		uuidv7_retry next;
		uint8_t action;
		uint64_t pause;
		if (uuidv7_retry_after_refusal(&r, max_attempts, timeout_us, jitter_unit(&seed), &next, &action, &pause) != UUIDV7_OK)
			die(PROG ": internal error in the daemon retry policy\n");
		if (action != UUIDV7_RETRY_SLEEP) {
			while (reply_len > 0 && (reply[reply_len - 1] == '\n' || reply[reply_len - 1] == '\r' ||
				reply[reply_len - 1] == ' ' || reply[reply_len - 1] == '\t')) reply_len--;
			fprintf(stderr, PROG ": daemon at %s is reachable but would not serve a UUID ", path);
			if (action == UUIDV7_RETRY_GIVE_UP_TIMEOUT)
				fprintf(stderr, "within the %lluus retry timeout (%lu attempts, waited %lluus)",
					(unsigned long long)timeout_us, (unsigned long)r.attempt, (unsigned long long)r.waited_us);
			else if (r.attempt <= 1)
				fputs("and retries are disabled (UUIDV7_DAEMON_NO_RETRY)", stderr);
			else
				fprintf(stderr, "after %lu attempts (waited %lluus)", (unsigned long)r.attempt, (unsigned long long)r.waited_us);
			if (reply_len > 0) fprintf(stderr, " (last reply: %.*s)", (int)reply_len, reply);
			fputs("; refusing to silently generate locally (that could break monotonicity). "
				"Retry, raise UUIDV7_DAEMON_RETRY_TIMEOUT_US, or stop the daemon with `uuidv7 --api +++`.\n", stderr);
			free(path);
			exit(1);
		}
		sleep_us(pause);
		r = next;
	}
}

#endif

static _Noreturn void refuse_range(const char *s) {
	fprintf(stderr, PROG ": timestamp out of range: %s (expected 0 to 9223372036854775807 nanoseconds since the Unix epoch)\n", s);
	exit(1);
}

/* Report a bad argument (fmt has one %s) with the usage hint, then exit 1. */
static _Noreturn void usage_error(const char *fmt, const char *arg) {
	fputs(PROG ": ", stderr);
	fprintf(stderr, fmt, arg);
	fputs("\nTry '" PROG " --help' for usage.\n", stderr);
	exit(1);
}

#ifndef __wasi__
static int daemon_api(const char *line) {
	enum sock_kind kind;
	char *path = resolve_socket(&kind);
#ifdef _WIN32
	WSADATA wsa;
	int started = WSAStartup(MAKEWORD(2, 2), &wsa) == 0;
	int ok = started && path && daemon_oneshot(path, line, strlen(line), NULL, 0, NULL, stdout);
	if (started) WSACleanup();
#else
	int ok = path && daemon_oneshot(path, line, strlen(line), NULL, 0, NULL, stdout);
#endif
	if (!ok) fprintf(stderr, PROG ": no daemon reachable at %s (connect refused)\n", path ? path : "");
	free(path);
	return ok && fflush(stdout) == 0 && !ferror(stdout) ? 0 : 1;
}

#endif

static void show_help(void) {
	fputs(
		"uuidv7 - Generate UUIDv7 with this project's nanosecond layout\n"
		"          Zig core + C CLI; the LuaJIT `uuidv7` is its reference implementation.\n"
		"\n"
		"Usage: uuidv7 [options] [nanoseconds-from-epoch]\n"
		"       uuidv7 --daemon [--service]\n"
		"\n"
		"Options:\n"
		"  --hyphen, --hyphens, -      Output with hyphens\n"
		"  -h, --help                  Show this help message\n"
		"  --about, -a                 One line: name, version, platform\n"
		"  --test                      Run the built-in self-test\n"
		"  --daemon [--service]        Serve the UUIDv7 socket protocol\n"
		"  --api, --raw, --socket-api  Send a protocol line to the daemon\n"
		"  --extract-timestamp <uuid>  Recover the epoch timestamp encoded in a UUIDv7\n"
		"  --extract-timestamp-ms <uuid>   ... as unix milliseconds (default)\n"
		"  --extract-timestamp-ns <uuid>   ... as unix nanoseconds (sub-ms precision)\n"
		"                              Accepts hyphenated or compact, any capitalization.\n"
		"                              -ns warns (sub-ms bits are only meaningful for UUIDs\n"
		"                              from this tool); mute with --mute-warning or\n"
		"                              UUIDV7_NS_EXTRACT_OK=1.\n"
		"\n"
		"Arguments:\n"
		"  nanoseconds-from-epoch      Optional explicit timestamp, 0 to 9223372036854775807\n"
		"  Options and the timestamp may appear in any order; if several timestamps are\n"
		"  given, the last one wins. After --, every argument is a timestamp. Any other\n"
		"  argument is an error.\n"
		"\n"
		"Strict ordering across processes comes from an exclusively locked counter file,\n"
		"/tmp/uuidv7-<uid>-<uuidv7>/sequence, an unguessable name remembered in\n"
		"~/.local/state/uuidv7/state-dir (Windows: %LOCALAPPDATA%\\Temp\\uuidv7\\sequence),\n"
		"not found through TMPDIR or HOME, and shared with the LuaJIT `uuidv7`;\n"
		"UUIDV7_STATE_DIR overrides the directory. Either CLI can run the daemon.\n"
		"A running daemon serves live requests; explicit timestamps stay local.\n"
		"Query its protocol with `uuidv7 --api h`. Service mode refuses l, r and +++.\n"
		"Socket order: UUIDV7_SOCK; an installed system service (/run/uuidv7/uuidv7.sock,\n"
		"macOS /var/run/uuidv7/uuidv7.sock, Windows %ProgramData%\\uuidv7\\uuidv7.sock;\n"
		"UUIDV7_SYSTEM_SOCK overrides) when its directory only root or you can write;\n"
		"then the per-user daemon. If the system socket refuses connections, the first\n"
		"3 requests in a row exit 75 (\"please try again\") while it restarts, then 1.\n"
		"Env: UUIDV7_STATE_DIR, UUIDV7_SOCK, UUIDV7_SYSTEM_SOCK, UUIDV7_NO_DAEMON,\n"
		"  UUIDV7_DAEMON_RETRIES, UUIDV7_DAEMON_RETRY_TIMEOUT_US, UUIDV7_DAEMON_NO_RETRY,\n"
		"  UUIDV7_NS_EXTRACT_OK, UUIDV7_SILENCE_INSECURE_RANDOM.\n"
		"\n"
		"Examples:\n"
		"  uuidv7                      Generate UUID without hyphens\n"
		"  uuidv7 --hyphen             Generate UUID with hyphens\n"
		"  uuidv7 1234567890123456789   Generate UUID with a static timestamp\n",
		stdout);
}

static int ns_warning_muted(void) {
	const char *v = getenv("UUIDV7_NS_EXTRACT_OK");
	if (!v) return 0;
	char low[8];
	size_t n = strlen(v);
	if (n >= sizeof low) return 0;
	for (size_t i = 0; i <= n; i++) low[i] = (char)((v[i] >= 'A' && v[i] <= 'Z') ? v[i] + 32 : v[i]);
	return !strcmp(low, "1") || !strcmp(low, "true");
}

static void extract(int argc, char **argv, int unit_ns) {
	const char *uuid = NULL;
	int muted = 0;
	for (int i = 2; i < argc; i++) {
		if (!strcmp(argv[i], "--mute-warning")) muted = 1;
		else if (!uuid) uuid = argv[i];
		else {
			fprintf(stderr, PROG ": unexpected argument '%s' (%s takes one UUID)\n", argv[i], argv[1]);
			exit(1);
		}
	}
	if (!uuid) uuid = "";
	char out[UUIDV7_DECIMAL_MAX];
	size_t len;
	if (uuidv7_extract(uuid, strlen(uuid), unit_ns, out, sizeof out, &len) != UUIDV7_OK) {
		fprintf(stderr, PROG ": expected 32 hex digits (with or without hyphens), got: %s\n", uuid);
		exit(1);
	}
	if (unit_ns && !muted && !ns_warning_muted())
		fputs("\x1b[31m" PROG " WARNING: nanosecond extraction is only meaningful for "
			"UUIDv7s generated by this tool; other generators may encode those bits differently. "
			"Use --extract-timestamp-ms for the standard field. Pass --mute-warning or set "
			"UUIDV7_NS_EXTRACT_OK=1 to mute this.\x1b[0m\n", stderr);
#ifdef __wasi__
	/* Report the parsed operand for the inspector without parsing argv twice. */
	inspected(uuid, strlen(uuid), unit_ns);
#endif
	emit_line(out, len);
}

static int self_test(void) {
	static const char vector[] = "017f22e2-79b0-7cc3-98c4-dc0c0c07398f";
	static const char timestamp[] = "1645557742000";
	static const char expected[] = "017f22e279b070008000000000000000\n017f22e279b070008000000000000001\n";
	char out[sizeof expected - 1], ms[UUIDV7_DECIMAL_MAX];
	size_t len;
	struct uuidv7_request request = { .count = 1, .time = INT64_C(1645557742000000000),
		.explicit_time = 1, .ephemeral = 1 };
	uuidv7_state state = {0};
	uint8_t kind, used, bytes[UUIDV7_BYTES];
	int ok = uuidv7_advance(NULL, request.time, 1, 0, &state, &kind, &used) == UUIDV7_OK &&
		uuidv7_encode(state.nanotime, state.counter, bytes, sizeof bytes) == UUIDV7_OK &&
		uuidv7_format(bytes, sizeof bytes, 0, out, sizeof out, &len) == UUIDV7_OK &&
		len == UUIDV7_COMPACT_LEN && memcmp(out, expected, len) == 0;
	ok = ok && build_batch(&state, 1, &request, out, NULL) &&
		memcmp(out, expected + UUIDV7_COMPACT_LEN + 1, UUIDV7_COMPACT_LEN + 1) == 0 &&
		uuidv7_extract(vector, sizeof vector - 1, 0, ms, sizeof ms, &len) == UUIDV7_OK &&
		len == sizeof timestamp - 1 && memcmp(ms, timestamp, len) == 0;
	if (!ok) { fputs(PROG ": self-test failed\n", stderr); return 1; }
	puts("uuidv7: self-test passed");
	return 0;
}

int main(int argc, char **argv) {
#ifdef _WIN32
	_setmode(_fileno(stdout), _O_BINARY);  /* "\n" line endings, as on Unix */
#endif
#ifdef UUIDV7Z_DEBUG_BUILD
	if (!getenv("MUTE_DEBUG_STATUS")) fputs("\x1b[33mDEBUG BUILD!\x1b[0m\n", stderr);
#endif
	if (argc > 1 && !strcmp(argv[1], "--daemon")) {
		for (int i = 2; i < argc; i++) {
			if (!strcmp(argv[i], "--service")) continue;
			fprintf(stderr, PROG ": unknown --daemon option: %s (only --service)\n", argv[i]);
			return 2;
		}
		return uuidv7_run_daemon(argv[0], argc > 2);
	}
	if (argc > 1 && (!strcmp(argv[1], "--api") || !strcmp(argv[1], "--raw") || !strcmp(argv[1], "--socket-api")))
		return daemon_api(argc > 2 ? argv[2] : "");
	if (argc > 1 && !strcmp(argv[1], "--test")) return self_test();
	if (argc > 1 && (!strcmp(argv[1], "--extract-timestamp") || !strcmp(argv[1], "--extract-timestamp-ms") ||
		!strcmp(argv[1], "--extract-timestamp-ns"))) {
		extract(argc, argv, !strcmp(argv[1], "--extract-timestamp-ns"));
		return 0;
	}
	/* Generation arguments, parsed left to right in any order: hyphen flags, an
	 * explicit timestamp (the last one wins; every one must be in range), and
	 * help/about (the last one wins). Anything else is an error, even alongside
	 * help, so a typo is never silently ignored. After "--", all are timestamps. */
	int hyphens = 0, has_static = 0, operands_only = 0;
	enum { GENERATE, HELP, ABOUT } action = GENERATE;
	int64_t static_ns = 0;
	for (int i = 1; i < argc; i++) {
		const char *a = argv[i];
		int64_t v;
		int rc = uuidv7_parse_timestamp(a, strlen(a), &v);
		if (rc == UUIDV7_ERR_RANGE) refuse_range(a);
		if (rc == UUIDV7_OK) { static_ns = v; has_static = 1; }
		else if (operands_only) usage_error("unexpected argument '%s' (expected a nanosecond timestamp)", a);
		else if (!strcmp(a, "--")) operands_only = 1;
		else if (!strcmp(a, "--hyphen") || !strcmp(a, "--hyphens") || !strcmp(a, "-")) hyphens = 1;
		else if (!strcmp(a, "-h") || !strcmp(a, "--help")) action = HELP;
		else if (!strcmp(a, "--about") || !strcmp(a, "-a")) action = ABOUT;
		else if (a[0] == '-') usage_error("unknown option '%s'", a);
		else usage_error("unexpected argument '%s' (expected a nanosecond timestamp)", a);
	}
	if (action == HELP) {
		show_help();
	} else if (action == ABOUT) {
		size_t vl;
		const char *v = uuidv7_version(&vl);
		printf(PROG " %.*s Generate UUIDv7 with nanosecond precision (" ARCH "-" OS ")\n", (int)vl, v);
	} else if (has_static || !try_daemon(hyphens)) {
		generate(has_static, static_ns, hyphens);
	}
	return 0;
}
