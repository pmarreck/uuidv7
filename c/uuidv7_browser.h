/* Host imports for the browser build of the C command. Each pointer is
 * borrowed for one synchronous call. Counter bytes never leave this page. */
#define ARCH "wasm32"
#define OS "wasi"
#define HOST(name) __attribute__((import_module("uuidv7"), import_name(name)))

HOST("now") int64_t uuidv7_now_ns(void);
HOST("random") int os_random(uint8_t *out, size_t len);
HOST("load") int load_counter(uuidv7_state *out, size_t len);
HOST("save") void save_counter(const uuidv7_state *state, size_t len);
HOST("inspected") void inspected(const char *text, size_t len, int ns);
#undef HOST

static _Noreturn void die(const char *message) {
	fputs(message, stderr);
	exit(1);
}

/* No socket discovery or service control in a browser. */
static int try_daemon(int hyphens) {
	(void)hyphens;
	return 0;
}

static int daemon_api(const char *line) {
	(void)line;
	die(PROG ": daemon sockets require the native CLI.\n");
}

int uuidv7_run_daemon(const char *exe, int service) {
	(void)exe;
	(void)service;
	die(PROG ": running a daemon requires the native CLI.\n");
}
