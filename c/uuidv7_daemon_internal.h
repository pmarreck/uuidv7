#ifndef UUIDV7_DAEMON_INTERNAL_H
#define UUIDV7_DAEMON_INTERNAL_H
#if defined(__linux__)
#define _GNU_SOURCE
#elif defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif

#include "uuidv7.h"
#include "uuidv7_daemon.h"

#include <errno.h>
#include <inttypes.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <afunix.h>
#include <windows.h>
typedef SOCKET socket_handle;
typedef WSAPOLLFD poll_entry;
#define BAD_SOCKET INVALID_SOCKET
#define close_socket closesocket
#define wait_sockets WSAPoll
#define process_id GetCurrentProcessId
#else
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>
typedef int socket_handle;
typedef struct pollfd poll_entry;
#define BAD_SOCKET (-1)
#define close_socket close
#define wait_sockets poll
#define process_id getpid
#endif
#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

enum { LINE_LIMIT = 64, CONNECTION_LIMIT = 256 };
enum action { SERVE, STOP, RESTART };
enum adoption { BOUND, HANDOFF, SYSTEMD };

struct server {
	char socket_path[sizeof ((struct sockaddr_un *)0)->sun_path];
	char started[32];
	char *state_dir;
	FILE *log;
	int service, state_failed;
	int64_t start_ns;
	size_t max_batch, last_batch, peak_batch, open_connections;
	uint64_t requests, served, connections, retries;
	struct uuidv7_batch_stats batch;
};

struct connection {
	size_t len;
	unsigned handshake;
	int discard;
	char line[LINE_LIMIT + 1];
};


struct telemetry;
uint64_t decimal(const char *text, const char **end);
void iso_time(char out[32], int64_t ns);
void json_string(char *out, const char *text);
void log_event(const struct server *s, socket_handle sock, const char *event, const char *line, const char *reason,
	const struct telemetry *trace);
int receive(struct server *s, struct connection *c, socket_handle sock, enum action *action);

#endif
