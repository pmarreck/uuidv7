#ifndef UUIDV7_DAEMON_H
#define UUIDV7_DAEMON_H
#include <stddef.h>
#include <stdint.h>

struct uuidv7_request {
	size_t count;
	int64_t time;
	int explicit_time, hyphens, ephemeral;
};

struct uuidv7_batch_stats {
	uint64_t same_ns, rollback, ts_ahead, insecure_rng;
};

/* The caller supplies count * (formatted UUID length + newline) bytes. An
 * empty request checks state accessibility without allocating any UUIDs. */
const char *uuidv7_batch(const char *dir, const struct uuidv7_request *request,
	char *output, struct uuidv7_batch_stats *stats);
void uuidv7_state_error(char *error, size_t capacity, const char *dir);
char *uuidv7_state_dir(void);
void uuidv7_ensure_dir(const char *dir);
int64_t uuidv7_now_ns(void);
int uuidv7_run_daemon(const char *exe, int service);

#endif
