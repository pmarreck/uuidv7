/* Warm compact IDs from the ReleaseFast library, as a C caller sees them.
 * Match uuidv7_bench's single in-memory stream, warmup and separate checks. */
#define _DEFAULT_SOURCE
#define _DARWIN_C_SOURCE
#include "uuidv7.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <time.h>
#include <unistd.h>

static void require(int ok, const char *message) {
	if (!ok) {
		fprintf(stderr, "uuidv7-bench-zig: %s\n", message);
		exit(1);
	}
}

/* Follow the native CLI's lazy seed path. A repeated tick needs no entropy. */
static void generate(uuidv7_state *state, int initialized, char *out) {
	struct timespec ts;
	require(clock_gettime(CLOCK_REALTIME, &ts) == 0, "clock_gettime failed");
	int64_t time_ns = (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
	const uuidv7_state *previous = initialized ? state : NULL;
	uuidv7_state next;
	uint8_t kind, used, bytes[UUIDV7_BYTES];
	size_t len;
	require(uuidv7_advance(previous, time_ns, 0, 0, &next, &kind, &used) == UUIDV7_OK, "advance failed");
	if (used) {
		uint64_t seed;
#ifdef __linux__
		require(getrandom(&seed, sizeof seed, 0) == sizeof seed, "getrandom failed");
#else
		require(getentropy(&seed, sizeof seed) == 0, "getentropy failed");
#endif
		require(uuidv7_advance(previous, time_ns, 0, seed, &next, &kind, &used) == UUIDV7_OK, "seed failed");
	}
	require(uuidv7_encode(next.nanotime, next.counter, bytes, sizeof bytes) == UUIDV7_OK, "encode failed");
	require(uuidv7_format(bytes, sizeof bytes, 0, out, UUIDV7_COMPACT_LEN, &len) == UUIDV7_OK &&
		len == UUIDV7_COMPACT_LEN, "format failed");
	*state = next;
}

// @big_o {"function":"bench.main","id":"zig_compact","n":"IDs","work":"generation calls","model":"O(n)"}
int main(int argc, char **argv) {
	char *end;
	const char *arg = argc == 2 ? argv[1] : "2000000";
	unsigned long count = strtoul(arg, &end, 10);
	require(argc <= 2 && arg[0] >= '0' && arg[0] <= '9' && !*end && count && count <= UINT32_MAX,
		"expected a positive 32-bit count");
	uuidv7_state state;
	char id[UUIDV7_COMPACT_LEN], prior[UUIDV7_COMPACT_LEN];
	for (unsigned i = 0; i < 100000; ++i) generate(&state, i != 0, id);

	uint64_t sink = 0;
	clock_t start = clock();
	require(start != (clock_t)-1, "CPU clock unavailable");
	for (unsigned long i = 0; i < count; ++i) {
		generate(&state, 1, id);
		sink += (unsigned char)id[0];
	}
	clock_t stop = clock();
	require(stop != (clock_t)-1 && stop > start && sink, "invalid CPU measurement");
	double secs = (double)(stop - start) / CLOCKS_PER_SEC;

	unsigned long sample = count < 250000 ? count : 250000;
	for (unsigned long i = 0; i < sample; ++i) {
		generate(&state, i != 0, id);
		require(id[12] == '7' && memchr("89ab", id[16], 4), "invalid version or variant");
		for (size_t j = 0; j < sizeof id; ++j)
			require(memchr("0123456789abcdef", id[j], 16) != NULL, "invalid hex");
		require(!i || memcmp(prior, id, sizeof id) < 0, "IDs out of order");
		memcpy(prior, id, sizeof id);
	}
	printf("produced %lu unhyphenated UUIDv7s in %.9f CPU s\n", count, secs);
	printf("  rate : %.0f /s\n  cost : %.1f ns per UUID\n", count / secs, secs * 1e9 / count);
	printf("  check: sample of %lu -> strictly increasing (unique + sorted), all valid (ver=7, variant=10xx)\n", sample);
	return 0;
}
