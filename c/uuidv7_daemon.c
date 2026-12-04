#include "uuidv7_daemon_internal.h"

static volatile sig_atomic_t stopping;
static void on_signal(int signal_number) { (void)signal_number; stopping = 1; }

static FILE *open_log(void) {
	const char *explicit_log = getenv("UUIDV7_LOG");
	const char *home = getenv("XDG_STATE_HOME");
	const char *suffix = "/uuidv7/uuidv7.log";
	if (!home) {
#ifdef _WIN32
		home = getenv("LOCALAPPDATA");
		if (!home) home = getenv("HOME");
#elif defined(__APPLE__)
		home = getenv("HOME");
		suffix = "/Library/Logs/uuidv7.log";
#else
		home = getenv("HOME");
		suffix = "/.local/state/uuidv7/uuidv7.log";
#endif
	}
	if (!home) home = ".";
	size_t size = (explicit_log ? strlen(explicit_log) : strlen(home) + strlen(suffix)) + 1;
	char *path = malloc(size);
	if (!path) return NULL;
	if (explicit_log) memcpy(path, explicit_log, size);
	else snprintf(path, size, "%s%s", home, suffix);
	char *leaf = strrchr(path, '/');
#ifdef _WIN32
	char *backslash = strrchr(path, '\\');
	if (!leaf || (backslash && backslash > leaf)) leaf = backslash;
#endif
	if (leaf && leaf != path) {
		char sep = *leaf;
		*leaf = 0;
		uuidv7_ensure_dir(path);
		*leaf = sep;
	}
	FILE *log = fopen(path, "ab");
	free(path);
	return log;
}

static void lifecycle(const struct server *s, const char *event, enum adoption adopted, const char *reason) {
	if (!s->log) return;
	int64_t now = uuidv7_now_ns();
	char iso[32], path[6 * sizeof s->socket_path + 3];
	size_t version_len;
	const char *version = uuidv7_version(&version_len);
	iso_time(iso, now);
	json_string(path, s->socket_path);
	fprintf(s->log, "{\"v\":1,\"ts\":\"%s\",\"ts_ms\":%" PRId64 ",\"event\":\"%s\",\"pid\":%lu,"
		"\"version\":\"%.*s\",\"socket\":%s,\"adopted\":%s,\"uuids_served\":%" PRIu64 ",\"requests\":%" PRIu64,
		iso, now / 1000000, event, (unsigned long)process_id(), (int)version_len, version, path,
		adopted == SYSTEMD ? "\"systemd\"" : adopted == HANDOFF ? "true" : "false", s->served, s->requests);
	if (reason) fprintf(s->log, ",\"reason\":\"%s\"", reason);
	fputs("}\n", s->log);
	fflush(s->log);
}

static int socket_mode(socket_handle sock, int nonblocking, int inherit) {
#ifdef _WIN32
	u_long mode = (u_long)nonblocking;
	return ioctlsocket(sock, FIONBIO, &mode) == 0 &&
		SetHandleInformation((HANDLE)sock, HANDLE_FLAG_INHERIT, inherit ? HANDLE_FLAG_INHERIT : 0);
#else
	int flags = fcntl(sock, F_GETFL);
	return flags >= 0 && fcntl(sock, F_SETFL, nonblocking ? flags | O_NONBLOCK : flags & ~O_NONBLOCK) == 0 &&
		fcntl(sock, F_SETFD, inherit ? 0 : FD_CLOEXEC) == 0;
#endif
}

static int is_listener(socket_handle sock) {
#if defined(__linux__)
	int listening = 0;
	socklen_t size = sizeof listening;
	return getsockopt(sock, SOL_SOCKET, SO_ACCEPTCONN, &listening, &size) == 0 && listening;
#else
	/* Darwin does not provide SO_ACCEPTCONN for AF_UNIX. For our own
	 * inherited descriptor, verify it is a named local stream socket. */
	int type = 0;
	struct sockaddr_un address = {0};
#ifdef _WIN32
	int size = sizeof type, address_size = sizeof address;
#else
	socklen_t size = sizeof type, address_size = sizeof address;
#endif
	return getsockopt(sock, SOL_SOCKET, SO_TYPE, (char *)&type, &size) == 0 && type == SOCK_STREAM &&
		getsockname(sock, (struct sockaddr *)&address, &address_size) == 0 &&
		address.sun_family == AF_UNIX && address.sun_path[0] != 0;
#endif
}

static socket_handle make_listener(const char *path, enum adoption *adopted) {
#ifndef _WIN32
	const char *pid = getenv("LISTEN_PID"), *fds = getenv("LISTEN_FDS");
	if (pid && fds && strtoull(pid, NULL, 10) == (uint64_t)process_id() && strtoull(fds, NULL, 10) >= 1) {
		unsetenv("LISTEN_PID");
		unsetenv("LISTEN_FDS");
		unsetenv("LISTEN_FDNAMES");
		*adopted = SYSTEMD;
		return is_listener(3) && socket_mode(3, 1, 0) ? 3 : BAD_SOCKET;
	}
#endif
	const char *handoff = getenv("UUIDV7_LISTEN_FD");
	if (handoff) {
		const char *end;
		uint64_t value = decimal(handoff, &end);
		if (end == handoff || *end || (uint64_t)(socket_handle)value != value) return BAD_SOCKET;
		socket_handle sock = (socket_handle)value;
#ifdef _WIN32
		SetEnvironmentVariableA("UUIDV7_LISTEN_FD", NULL);
#else
		unsetenv("UUIDV7_LISTEN_FD");
#endif
		*adopted = HANDOFF;
		return is_listener(sock) && socket_mode(sock, 1, 0) ? sock : BAD_SOCKET;
	}
	struct sockaddr_un addr = {0};
	addr.sun_family = AF_UNIX;
	strcpy(addr.sun_path, path);
	socket_handle sock = socket(AF_UNIX, SOCK_STREAM, 0);
	if (sock == BAD_SOCKET) return BAD_SOCKET;
	if (!socket_mode(sock, 1, 0)) { close_socket(sock); return BAD_SOCKET; }

	/* Leave an active listener and any non-socket path alone. */
#ifdef _WIN32
	DWORD attributes = GetFileAttributesA(path);
	int removable = attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_REPARSE_POINT);
#else
	struct stat st;
	int removable = lstat(path, &st) == 0 && S_ISSOCK(st.st_mode) && st.st_uid == geteuid();
#endif
	if (removable) {
		socket_handle probe = socket(AF_UNIX, SOCK_STREAM, 0);
		if (probe == BAD_SOCKET) { close_socket(sock); return BAD_SOCKET; }
		int connected = connect(probe, (struct sockaddr *)&addr, sizeof addr) == 0;
#ifdef _WIN32
		int stale = !connected && WSAGetLastError() == WSAECONNREFUSED;
#else
		int stale = !connected && errno == ECONNREFUSED;
#endif
		close_socket(probe);
		if (!stale || remove(path) != 0) { close_socket(sock); return BAD_SOCKET; }
	}
#ifndef _WIN32
	mode_t mask = umask(0177);
#endif
	int bound = bind(sock, (struct sockaddr *)&addr, sizeof addr) == 0;
#ifndef _WIN32
	umask(mask);
#endif
	if (!bound) {
		close_socket(sock);
		return BAD_SOCKET;
	}
	if (listen(sock, 64) == 0) return sock;
	close_socket(sock);
	remove(path);
	return BAD_SOCKET;
}

static void accept_connection(struct server *s, poll_entry entries[], struct connection clients[],
	size_t *count) {
	socket_handle sock = accept(entries[0].fd, NULL, NULL);
	if (sock == BAD_SOCKET) return;
	if (*count > CONNECTION_LIMIT || !socket_mode(sock, 0, 0)) { close_socket(sock); return; }
#ifdef _WIN32
	DWORD timeout = 1000;
#else
	struct timeval timeout = { .tv_sec = 1 };
#endif
	if (setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, (const char *)&timeout, sizeof timeout) != 0) {
		close_socket(sock);
		return;
	}
	entries[*count] = (poll_entry){ .fd = sock, .events = POLLIN };
	clients[*count] = (struct connection){0};
	(*count)++;
	s->open_connections++;
	s->connections++;
}

static int restart_daemon(const char *exe, socket_handle sock) {
	char descriptor[32];
	snprintf(descriptor, sizeof descriptor, "%" PRIuPTR, (uintptr_t)sock);
	if (!socket_mode(sock, 1, 1)) return 0;
#ifdef _WIN32
	(void)exe;
	for (int i = STD_INPUT_HANDLE; i >= (int)STD_ERROR_HANDLE; i--) {
		HANDLE h = GetStdHandle((DWORD)i);
		if (h && h != INVALID_HANDLE_VALUE) SetHandleInformation(h, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT);
	}
	char image[4096], command[4140];
	DWORD len = GetModuleFileNameA(NULL, image, sizeof image);
	if (!len || len >= sizeof image || !SetEnvironmentVariableA("UUIDV7_LISTEN_FD", descriptor)) return 0;
	snprintf(command, sizeof command, "\"%s\" --daemon", image);
	STARTUPINFOA info = { .cb = sizeof info };
	PROCESS_INFORMATION child;
	if (!CreateProcessA(image, command, NULL, NULL, TRUE, 0, NULL, NULL, &info, &child)) return 0;
	CloseHandle(child.hThread);
	CloseHandle(child.hProcess);
	return 1;
#else
	if (setenv("UUIDV7_LISTEN_FD", descriptor, 1) != 0) return 0;
	execlp(exe, exe, "--daemon", (char *)NULL);
	return 0;
#endif
}

static int configure_socket(struct server *s) {
	const char *override = getenv("UUIDV7_SOCK");
	int n = override ? snprintf(s->socket_path, sizeof s->socket_path, "%s", override)
		: s->state_dir ? snprintf(s->socket_path, sizeof s->socket_path, "%s/uuidv7.sock", s->state_dir) : -1;
	if (n <= 0 || (size_t)n >= sizeof s->socket_path) return 0;
	if (override) {
		char parent[sizeof s->socket_path];
		strcpy(parent, s->socket_path);
		char *slash = strrchr(parent, '/');
#ifdef _WIN32
		char *backslash = strrchr(parent, '\\');
		if (!slash || (backslash && backslash > slash)) slash = backslash;
#endif
		if (slash && slash != parent) {
			*slash = 0;
			uuidv7_ensure_dir(parent);
		}
	}
	return 1;
}

int uuidv7_run_daemon(const char *exe, int service) {
#ifdef _WIN32
	WSADATA wsa;
	if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) return 1;
#endif
	struct server s = { .state_dir = uuidv7_state_dir(), .service = service, .start_ns = uuidv7_now_ns() };
	iso_time(s.started, s.start_ns);
	s.log = open_log();
	const char *limit = getenv("UUIDV7_MAX_BATCH"), *end;
	uint64_t max_batch = limit ? decimal(limit, &end) : 0;
	s.max_batch = limit && !*end && max_batch && max_batch <= SIZE_MAX / (UUIDV7_HYPHENATED_LEN + 1)
		? (size_t)max_batch : 1000;
	int result = 1;
	const struct uuidv7_request check = {0};
	const char *why = uuidv7_batch(s.state_dir, &check, NULL, NULL);
	if (why) {
		char error[1280];
		uuidv7_state_error(error, sizeof error, s.state_dir);
		fprintf(stderr, "uuidv7: error: %s\n", error);
		log_event(&s, BAD_SOCKET, "error", NULL, error, NULL);
		goto done;
	}
	if (!configure_socket(&s)) {
		fputs("uuidv7: error: unusable daemon socket path\n", stderr);
		goto done;
	}
	enum adoption adopted = BOUND;
	socket_handle listener = make_listener(s.socket_path, &adopted);
	if (listener == BAD_SOCKET) {
		fprintf(stderr, "uuidv7: error: cannot listen on %s\n", s.socket_path);
		goto done;
	}
	stopping = 0;
	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
#ifndef _WIN32
	signal(SIGPIPE, SIG_IGN);
#endif
	lifecycle(&s, adopted == BOUND ? "start" : "restart-ready", adopted, NULL);
	printf("UUIDV7-LISTENING %s\n", s.socket_path);
	fflush(stdout);

	poll_entry entries[CONNECTION_LIMIT + 1] = { { .fd = listener, .events = POLLIN } };
	struct connection clients[CONNECTION_LIMIT + 1];
	size_t count = 1;
	enum action action = SERVE;
	while (!stopping && action == SERVE) {
		int ready = wait_sockets(entries, (unsigned)count, 1000);
		if (ready < 0) {
#ifndef _WIN32
			if (errno == EINTR) continue;
#endif
			break;
		}
		for (size_t i = 1; i < count && action == SERVE;) {
			if (entries[i].revents && !receive(&s, &clients[i], entries[i].fd, &action)) {
				close_socket(entries[i].fd);
				s.open_connections--;
				count--;
				if (i < count) {
					entries[i] = entries[count];
					clients[i] = clients[count];
				}
			} else i++;
		}
		if (action == SERVE && (entries[0].revents & POLLIN)) accept_connection(&s, entries, clients, &count);
	}
	for (size_t i = 1; i < count; i++) close_socket(entries[i].fd);
	result = stopping || action == STOP ? 0 : 1;
	if (action == RESTART) {
		lifecycle(&s, "restart", adopted, NULL);
		if (s.log) fclose(s.log);
		s.log = NULL;
		if (restart_daemon(exe, listener)) { close_socket(listener); result = 0; goto done; }
		fputs("uuidv7: daemon restart failed\n", stderr);
	} else lifecycle(&s, "shutdown", adopted, stopping ? "signal" : action == STOP ? "command" : "poll");
	close_socket(listener);
	if (adopted != SYSTEMD) remove(s.socket_path);
done:
	if (s.log) fclose(s.log);
	free(s.state_dir);
#ifdef _WIN32
	WSACleanup();
#endif
	return result;
}
