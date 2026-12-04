#include "uuidv7_daemon_internal.h"

static const char protocol_help[] =
	"uuidv7 daemon protocol (UDS, line-based, newline-terminated):\n"
	"  <empty>     one compact UUIDv7\n"
	"  c<N>        request N UUIDs\n"
	"  -           hyphenated output\n"
	"  tn<ns>      explicit time, nanoseconds\n"
	"  tm<ms>      explicit time, milliseconds\n"
	"  *           ephemeral (needs tn/tm): isolated, never affects the live stream\n"
	"  R<n> W<us>  client retry telemetry: attempt # and microseconds waited (logged)\n"
	"  example: c5-tm1700000000000\n"
	"  PING->OK  s->status(text)  sj->status(JSON)  l->log stats\n"
	"  r->restart  +++ ->shutdown  h or ? ->this help\n"
	"  handshake (no newline): SYN(0x16) -> SYNACK(0x16 0x06) -> ACK(0x06)\n";

static int send_all(socket_handle sock, const char *data, size_t len) {
	for (size_t pos = 0; pos < len;) {
		int n = (int)send(sock, data + pos, (int)(len - pos > 65536 ? 65536 : len - pos), MSG_NOSIGNAL);
		if (n <= 0) return 0;
		pos += (size_t)n;
	}
	return 1;
}

static int send_text(socket_handle sock, const char *text) {
	return send_all(sock, text, strlen(text));
}

uint64_t decimal(const char *text, const char **end) {
	uint64_t value = 0;
	while (*text >= '0' && *text <= '9') {
		unsigned digit = (unsigned)(*text++ - '0');
		value = value > (UINT64_MAX - digit) / 10 ? UINT64_MAX : value * 10 + digit;
	}
	*end = text;
	return value;
}

struct telemetry {
	uint64_t attempt, waited;
	int has_attempt, has_waited;
};

static const char *parse_line(const char *line, struct uuidv7_request *req,
	struct telemetry *trace, size_t max_batch, char *error, size_t capacity) {
	uint64_t count = 1;
	while (*line) {
		char token = *line++;
		switch (token) {
		case '-': req->hyphens = 1; continue;
		case '*': req->ephemeral = 1; continue;
		case 't': {
			if (req->explicit_time) return "duplicate time token";
			char unit = *line++;
			if (unit != 'n' && unit != 'm') return "time unit must be n or m";
			const char *end;
			decimal(line, &end);
			if (line == end) return "time needs digits";
			int64_t value;
			if (uuidv7_parse_timestamp(line, (size_t)(end - line), &value) != UUIDV7_OK ||
				(unit == 'm' && uuidv7_ms_to_ns(value, &value) != UUIDV7_OK)) return "timestamp out of range";
			req->time = value;
			req->explicit_time = 1;
			line = end;
			continue;
		}
		case 'c': case 'R': case 'W': {
			const char *end;
			uint64_t value = decimal(line, &end);
			if (line == end) {
				snprintf(error, capacity, "%c needs a number", token);
				return error;
			}
			if (token == 'c') count = value;
			if (token == 'R') { trace->has_attempt = 1; trace->attempt = value; }
			if (token == 'W') { trace->has_waited = 1; trace->waited = value; }
			line = end;
			continue;
		}
		default:
			snprintf(error, capacity, "unknown token '%c'", (unsigned char)token);
			return error;
		}
	}
	if (req->ephemeral && !req->explicit_time) return "* requires tn/tm";
	if (!count) return "count must be >= 1";
	if (count > max_batch) {
		snprintf(error, capacity, "too many requested (max %zu)", max_batch);
		return error;
	}
	req->count = (size_t)count;
	return NULL;
}

void iso_time(char out[32], int64_t ns) {
	time_t sec = (time_t)(ns / 1000000000);
	struct tm *utc = gmtime(&sec);
	char prefix[24];
	if (!utc || !strftime(prefix, sizeof prefix, "%Y-%m-%dT%H:%M:%S", utc)) prefix[0] = 0;
	snprintf(out, 32, "%s.%03dZ", prefix, (int)(ns / 1000000 % 1000));
}

/* Escape ASCII control characters and non-ASCII bytes in incoming protocol
 * text so even invalid UTF-8 cannot produce an invalid JSON log record. */
void json_string(char *out, const char *text) {
	static const char hex[] = "0123456789abcdef";
	*out++ = '"';
	for (; *text; text++) {
		unsigned char ch = (unsigned char)*text;
		if (ch == '"' || ch == '\\') { *out++ = '\\'; *out++ = (char)ch; }
		else if (ch < 32 || ch >= 127) {
			memcpy(out, "\\u00", 4);
			out += 4;
			*out++ = hex[ch >> 4];
			*out++ = hex[ch & 15];
		} else *out++ = (char)ch;
	}
	*out++ = '"';
	*out = 0;
}

static void status(char out[2048], const struct server *s, int json) {
	int64_t now = uuidv7_now_ns();
	char iso[32], socket_json[sizeof s->socket_path * 6 + 3];
	iso_time(iso, now);
	json_string(socket_json, s->socket_path);
	size_t version_len;
	const char *version = uuidv7_version(&version_len);
	uint64_t up = now > s->start_ns ? (uint64_t)(now - s->start_ns) / 1000000000 : 0;
	const char *format = json
		? "{\"event\":\"stats\",\"version\":\"%.*s\",\"pid\":%lu,\"socket\":%s,\"started\":\"%s\",\"now\":\"%s\","
			"\"uptime_s\":%" PRIu64 ",\"requests\":%" PRIu64 ",\"uuids_served\":%" PRIu64 ","
			"\"last_batch\":%zu,\"peak_batch\":%zu,\"max_batch\":%zu,\"same_ns_bumps\":%" PRIu64 ","
			"\"rollback_events\":%" PRIu64 ",\"ts_ahead_events\":%" PRIu64 ",\"insecure_rng\":%" PRIu64 ","
			"\"conns_open\":%zu,\"conns_served\":%" PRIu64 ",\"retries\":%" PRIu64 "}\n"
		: "version:         %.*s\npid:             %lu\nsocket:          %s\nstarted:         %s\nnow:             %s\n"
			"uptime_s:        %" PRIu64 "\nrequests:        %" PRIu64 "\nuuids_served:    %" PRIu64 "\n"
			"last_batch:      %zu\npeak_batch:      %zu\nmax_batch:       %zu\nsame_ns_bumps:   %" PRIu64 "\n"
			"rollback_events: %" PRIu64 "\nts_ahead_events: %" PRIu64 "\ninsecure_rng:    %" PRIu64 "\n"
			"conns_open:      %zu\nconns_served:    %" PRIu64 "\nretries:         %" PRIu64 "\n";
	snprintf(out, 2048, format, (int)version_len, version, (unsigned long)process_id(),
		json ? socket_json : s->socket_path, s->started, iso, up, s->requests, s->served,
		s->last_batch, s->peak_batch, s->max_batch, s->batch.same_ns, s->batch.rollback, s->batch.ts_ahead,
		s->batch.insecure_rng, s->open_connections, s->connections, s->retries);
}

static void log_peer(FILE *log, socket_handle sock) {
	if (sock == BAD_SOCKET) return;
#ifdef __linux__
	struct ucred cred;
	socklen_t len = sizeof cred;
	if (getsockopt(sock, SOL_SOCKET, SO_PEERCRED, &cred, &len) == 0)
		fprintf(log, ",\"peer_uid\":%lu", (unsigned long)cred.uid);
#elif defined(__APPLE__)
	uid_t uid;
	gid_t gid;
	if (getpeereid(sock, &uid, &gid) == 0) fprintf(log, ",\"peer_uid\":%lu", (unsigned long)uid);
#else
	(void)log;
#endif
}

void log_event(const struct server *s, socket_handle sock, const char *event, const char *line, const char *reason,
	const struct telemetry *trace) {
	if (!s->log) return;
	int64_t now = uuidv7_now_ns();
	char iso[32], quoted[6 * 1536 + 3];
	iso_time(iso, now);
	fprintf(s->log, "{\"v\":1,\"ts\":\"%s\",\"ts_ms\":%" PRId64 ",\"event\":\"%s\"", iso, now / 1000000, event);
	if (line) {
		json_string(quoted, line);
		fprintf(s->log, ",\"request\":%s", quoted);
	}
	if (reason) {
		char bounded[1537];
		snprintf(bounded, sizeof bounded, "%s", reason);
		json_string(quoted, bounded);
		fprintf(s->log, ",\"reason\":%s", quoted);
	}
	if (trace && trace->has_attempt) fprintf(s->log, ",\"attempt\":%" PRIu64, trace->attempt);
	if (trace && trace->has_waited) fprintf(s->log, ",\"waited_us\":%" PRIu64, trace->waited);
	log_peer(s->log, sock);
	fputs("}\n", s->log);
	fflush(s->log);
}

static int respond_error(struct server *s, socket_handle sock, const char *line, const char *error) {
	char response[1536];
	snprintf(response, sizeof response, "ERR %s\n", error);
	log_event(s, sock, "error", line, error, NULL);
	return send_text(sock, response);
}

static int dispatch(struct server *s, socket_handle sock, const char *line, size_t len, enum action *action) {
	s->requests++;
	if (memchr(line, 0, len)) return respond_error(s, sock, NULL, "invalid protocol line");
	if (!strcmp(line, "PING")) return send_text(sock, "OK\n");
	if (!strcmp(line, "h") || !strcmp(line, "?")) return send_text(sock, protocol_help);
	if (!strcmp(line, "s") || !strcmp(line, "sj")) {
		char out[2048];
		status(out, s, line[1] == 'j');
		return send_text(sock, out);
	}
	if (!strcmp(line, "l") || !strcmp(line, "r") || !strcmp(line, "+++")) {
		if (s->service) {
			log_event(s, sock, "error", line, "control command refused in service mode", NULL);
			return send_text(sock, "ERR control command refused in service mode (use the service manager)\n");
		}
		if (*line == 'l' && s->log) {
			char out[2048], iso[32];
			int64_t now = uuidv7_now_ns();
			iso_time(iso, now);
			status(out, s, 1);
			fprintf(s->log, "{\"v\":1,\"ts\":\"%s\",\"ts_ms\":%" PRId64 ",%s", iso, now / 1000000, out + 1);
			fflush(s->log);
		}
		if (*line == 'r') *action = RESTART;
		if (*line == '+') *action = STOP;
		return send_text(sock, "OK\n");
	}
	struct uuidv7_request req = {0};
	struct telemetry trace = {0};
	char message[1280];
	const char *why = parse_line(line, &req, &trace, s->max_batch, message, sizeof message);
	if (why) return respond_error(s, sock, line, why);
	if (req.explicit_time && !req.ephemeral && req.time - INT64_C(1000000000) > uuidv7_now_ns())
		return respond_error(s, sock, line, "timestamp more than 1s in the future (add * for ephemeral)");
	if (trace.has_attempt) {
		s->retries++;
		log_event(s, sock, "retry", line, NULL, &trace);
	}
	size_t len_out = req.count * (1 + (req.hyphens ? UUIDV7_HYPHENATED_LEN : UUIDV7_COMPACT_LEN));
	char *out = malloc(len_out);
	if (!out) return respond_error(s, sock, line, "out of memory");
	struct uuidv7_batch_stats batch = {0};
	why = uuidv7_batch(s->state_dir, &req, out, &batch);
	if (why) {
		free(out);
		if (!strcmp(why, "state")) {
			uuidv7_state_error(message, sizeof message, s->state_dir);
			why = message;
		}
		if (!req.ephemeral && !s->state_failed) {
			fprintf(stderr, "uuidv7: error: %s\n", why);
			fflush(stderr);
		}
		if (!req.ephemeral) s->state_failed = 1;
		return respond_error(s, sock, line, why);
	}
	if (!req.ephemeral) {
		s->state_failed = 0;
		s->batch.same_ns += batch.same_ns;
		s->batch.rollback += batch.rollback;
		s->batch.ts_ahead += batch.ts_ahead;
	}
	s->batch.insecure_rng += batch.insecure_rng;
	s->served += req.count;
	s->last_batch = req.count;
	if (req.count > s->peak_batch) s->peak_batch = req.count;
	int ok = send_all(sock, out, len_out);
	free(out);
	return ok;
}

int receive(struct server *s, struct connection *c, socket_handle sock, enum action *action) {
	char buf[4096];
	int n = (int)recv(sock, buf, sizeof buf, 0);
	for (int i = 0; i < n && *action == SERVE; i++) {
		unsigned char ch = (unsigned char)buf[i];
		if (c->handshake == 0 && ch == 0x16) {
			if (!send_all(sock, "\x16\x06", 2)) return 0;
			c->handshake = 1;
			continue;
		}
		if (c->handshake == 1 && ch == 0x06) { c->handshake = 2; continue; }
		c->handshake = 2;
		if (ch == '\n') {
			c->line[c->len] = 0;
			if (!c->discard && !dispatch(s, sock, c->line, c->len, action)) return 0;
			c->len = 0;
			c->discard = 0;
		} else if (!c->discard) {
			if (c->len < LINE_LIMIT) c->line[c->len++] = (char)ch;
			else {
				c->line[c->len] = 0;
				if (!respond_error(s, sock, c->line, "line too long (max 64)")) return 0;
				c->discard = 1;
			}
		}
	}
	return n > 0;
}
