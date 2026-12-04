# uuidv7

[![Mechatron Prime CI](https://img.shields.io/endpoint?url=https%3A%2F%2Fthelio-nixos.tail66c90.ts.net%2Fbadges%2Fuuidv7.json&style=for-the-badge)](https://thelio-nixos.tail66c90.ts.net/mechatron-prime/)

A small, fast [UUIDv7](https://www.rfc-editor.org/rfc/rfc9562) generator, in two
implementations: the original in [LuaJIT](https://luajit.org/) (`uuidv7`, with an
optional daemon) and a port with a pure [Zig](https://ziglang.org/) core, a C ABI and
a C CLI (`uuidv7z`). The LuaJIT version is the reference: differential tests require
the Zig port to produce byte-identical results for identical inputs. UUIDv7 values are **time-ordered**, so they sort
chronologically and make excellent database primary keys (far better index locality
than random UUIDv4).

RFC 9562 compliant: 48-bit millisecond Unix timestamp, version/variant bits, and a
12-bit monotonic counter so that multiple UUIDs minted within the same millisecond
remain strictly ordered and unique.

## Features

- **Strictly monotonic & time-ordered** — lexicographic order == chronological order,
  with no reliance on randomness for ordering
- **True nanosecond precision on Linux *and* macOS** — `clock_gettime(CLOCK_REALTIME)`
  (macOS ≥ 10.12), not microsecond `gettimeofday`
- **Sub-millisecond ordering for free** — the low 20 bits of the nanosecond-within-ms go
  into `rand_a` + the top of `rand_b` (RFC 9562 Method 3), giving ~1 ns ordering
  resolution; per-millisecond monotonicity comes from the clock, not a counter
- **54-bit monotonic counter** in the rest of `rand_b` — random-initialized each
  nanosecond tick, incremented only on a same-nanosecond collision (so in practice every
  UUID still carries ~53 bits of fresh entropy). Cross-process via an exclusively locked
  counter file (`flock` on Linux and macOS, `LockFileEx` on Windows) in a per-user state
  directory (see below)
- **Clock-rollback safe** — freeze-and-increment keeps monotonicity regardless of how far
  the wall clock jumps back (the 54-bit counter can't overflow in any real window)
- **Hyphenated or compact** output; **zero heavy deps** — just LuaJIT
- **Reversible timestamps** — recover the exact epoch time encoded in a UUIDv7 (this
  tool's nanosecond precision included) with `--extract-timestamp[-ms|-ns]`, independent
  of the counter/random bits

### Behavior & environment

- `uuidv7 <nanoseconds>` uses an explicit timestamp (honored *exactly* — 64-bit-parsed,
  not rounded through a double), useful for testing/reproducibility. It must be in
  0..9223372036854775807; anything else exits 1 with "timestamp out of range" (a UUIDv7
  cannot encode pre-1970 time, and an overflow must not silently become a wrong time).
  Options and the timestamp may come in any order (`uuidv7 123 --hyphen`); with several
  timestamps the last one wins, `--` ends option parsing, and any other argument exits 1.
- Counter state lives in one per-user directory, never found through `TMPDIR`, `HOME`
  or `XDG_*`, so every shell, Nix dev shell, cron job and service of a user shares it:
  on Linux and macOS `/tmp/uuidv7-<uid>-<uuidv7>/` (`<uid>` is the effective user ID; the
  UUIDv7 makes the name unguessable), on Windows `%LOCALAPPDATA%\Temp\uuidv7\`. The name is
  remembered in `~/.local/state/uuidv7/state-dir`, with `~` taken from the account
  database rather than `$HOME` (`UUIDV7_STATE_HOME` overrides that directory). If another
  user takes the remembered name (it can be seen in `/tmp`, and recreated by anyone after a
  reboot), a new name is chosen, so nobody else can block your counter. It holds the counter file `sequence` and
  the daemon socket `uuidv7.sock`. `/tmp` keeps the per-call writes in RAM where it is
  tmpfs (common on Linux) or a RAM disk; on Windows the file is created with
  `FILE_ATTRIBUTE_TEMPORARY` so the cache manager keeps it in memory. The state does not
  survive a reboot; ordering across one relies on the clock. Because `/tmp` is shared,
  the directory is created 0700 and used only if it is a real directory (not a symlink)
  owned by the user with no group or other access. Otherwise nothing hands out a UUID,
  because one from a counter of its own would not be ordered with other processes'
  UUIDs: the CLIs exit 1 (`error: cannot use the counter state in <dir> ...`), the daemon
  refuses to start (so a misconfigured service fails, with the reason in its journal),
  and a running daemon answers `ERR` until the state file is usable again. Ordering is per user:
  different accounts keep separate counters. A service with a private `/tmp` (systemd
  `PrivateTmp=`) sees a different directory.
- `UUIDV7_STATE_DIR` — use this directory instead (tests, deliberate isolation).
- `UUIDV7_SILENCE_INSECURE_RANDOM=1` — mute the red stderr warning that fires if no secure
  RNG (`getrandom`/`getentropy`/`/dev/urandom`) is available and it must fall back to the
  non-cryptographic `math.random`.
- `UUIDV7_NS_EXTRACT_OK=1` (or `--mute-warning`) — mute the stderr warning that
  `--extract-timestamp-ns` prints, reminding that sub-millisecond bits are only
  meaningful for UUIDs generated by this tool.

## Usage

```sh
uuidv7                      # 019e8570aa20718baaf95dbc246169f9
uuidv7 --hyphen             # 019e8570-aa29-7367-9482-75b33fab32b6
uuidv7 -                    # short form for --hyphen
uuidv7 1234567890123456789  # use a static timestamp (nanoseconds from epoch)

# Recover the original timestamp from a UUIDv7 (hyphenated or compact, any case):
uuidv7 --extract-timestamp-ms 017f22e2-79b0-77ff-bfc9-0c9a45e78a47  # 1645557742000
uuidv7 --extract-timestamp-ns 017f22e279b077ffbfc90c9a45e78a47      # 1645557742000524287
uuidv7 --extract-timestamp    017f22e279b077ffbfc90c9a45e78a47      # defaults to ms
```

Run `uuidv7 --help` for the full list.

## Platforms

| Platform | `uuidv7` (LuaJIT) | `uuidv7z` (Zig + C) | How it was verified |
|---|---|---|---|
| Linux x86_64 | yes, with daemon | yes (static musl) | `./test` on real hardware and in `nix flake check` (Mechatron Prime CI) |
| macOS aarch64 | yes, with daemon | yes | `./test` on a real Apple-silicon Mac (macOS 26.7) |
| Windows x86_64 | yes, with daemon | yes | `./test` under Git Bash on real Windows 10, with a static mingw LuaJIT and cross-compiled `uuidv7z.exe`/`uuidv7.dll` |
| Linux aarch64 | expected (not run) | yes (static musl) | QEMU user-mode emulation on x86_64: the Zig unit tests and the `uuidv7z` CLI differential pass; no run on real aarch64 Linux hardware |
| Windows aarch64 | expected (not run) | cross-compiled | build and file-header check only (`./build-all`) |

On Windows the clock is `GetSystemTimePreciseAsFileTime` (100 ns ticks; the counter keeps
values strictly ordered within a tick), randomness comes from `BCryptGenRandom`, and the
daemon runs on Winsock's Unix-domain sockets (Windows 10 version 1803 or later); see
[Daemon](#daemon) for the differences. Coarse clocks are covered by
`tests/uuidv7_clock_test`, which injects 1 ms, 100 ns and 1 ns clocks, including clocks
that step backward, and requires strictly increasing, unique output.

## uuidv7z: the Zig port

```sh
./build                      # build with Nix and publish bin/$PLATFORM/uuidv7z
./build --debug              # publish the Nix Debug build
./build-all                  # cross-compile all targets into zig-out/<triple>/ReleaseFast
uuidv7z --hyphen             # after PATH includes bin/$PLATFORM/
```

`PLATFORM` names the native execution platform, for example `linux-amd64` or
`macos-arm64`. The build infers it when unset and verifies the executable before
publishing a link to the Nix output. If your shell discovers project directories
at startup, refresh its PATH after the first build.

`uuidv7z` accepts the same arguments and produces the same results as `uuidv7`, except
that it cannot run the daemon (`--daemon`/`--api` are refused), has no `--test`, and
`--about` prints its version and platform. Both CLIs keep machine-wide order:

- Without a daemon they share one exclusively locked counter file, `sequence` in the
  per-user state directory (same `<nanotime>:<counter>` text and the same
  `flock`/`LockFileEx` locking).
- With a `uuidv7 --daemon` running, `uuidv7z` is a client of it just as `uuidv7` is: live
  requests go to the daemon's one counter, with the same socket lookup, the same bounded
  retries (the policy is ported into the Zig core and checked against the LuaJIT client),
  and the same refusal to fall back to local generation when a reachable daemon will not
  serve. Explicit timestamps and `UUIDV7_NO_DAEMON` stay local.

The pieces:

- `src/uuidv7.zig`: the pure core. No I/O, clock or allocation; the caller passes the
  time, a random value and the stored counter state.
- `include/uuidv7.h` and `src/ffi.zig`: the C ABI (pointer + length buffers, no
  NUL-terminated strings), built as `libuuidv7.a` and a shared library.
- `c/uuidv7z.c`: the CLI. It does all the I/O and calls the core only through the C ABI.

Build products per target: `x86_64-linux-musl` and `aarch64-linux-musl` (static
executables), `aarch64-macos`, `x86_64-windows-gnu` and `aarch64-windows-gnu`. The
core also compiles for `wasm32-freestanding` (`./build-all` checks this), so it could
serve JavaScript hosts that cannot run LuaJIT; no such integration exists yet.

## Daemon

`uuidv7 --daemon` runs a single-threaded, `poll(2)`-based **Unix-domain-socket** server
(`uuidv7.sock` in the per-user state directory, or `$UUIDV7_SOCK`; mode `0600`). On Windows
it uses Winsock's AF_UNIX sockets and `WSAPoll` (Windows 10 version 1803 or later), with the
log in `%LOCALAPPDATA%\uuidv7\uuidv7.log`. Three things differ there. Access control comes
from the per-user state directory, because Winsock has
no file mode or peer-credential call for these sockets, so the log records no peer UID.
Restart (`r`) hands the open listener to a new process instead of re-executing in place,
so the PID changes. Ctrl-C ends the daemon immediately rather than running its shutdown
logging, and the next start replaces the stale socket file. All OS-specific calls live in
`lib/uuidv7_net.lua`. The daemon's counter is the same locked per-user state file the
standalone CLIs use: each request takes the lock once (a batch included), reads the state,
and writes the new state back before replying. Daemon and standalone calls therefore share
one sequence, and a crash or hard kill loses nothing. Measured on Linux with the file on
tmpfs, this raised a single request from 41 to 68&nbsp;µs and a 1000-UUID batch from 3.0 to
3.4&nbsp;µs per UUID, against an in-memory counter.
The plain `uuidv7` CLI **transparently uses the daemon** for live generation when its
socket is reachable (no auto-spawn). When a daemon *is* reachable it is authoritative: the
CLI gets the UUID from it and **never silently generates locally**: a daemon that answers
but will not serve is a fault to report, and a daemon whose state the CLI cannot reach (the
planned system service keeps its own) would otherwise get values that sort out of order. If the daemon
momentarily won't serve, the CLI retries with tiny exponential backoff (50&nbsp;µs base,
~1.5× with jitter), tagging each retry with `R<attempt>`/`W<µs-waited>` tokens the daemon
logs, then **errors** once the attempt cap (`UUIDV7_DAEMON_RETRIES`, default 20) or the
wait timeout (`UUIDV7_DAEMON_RETRY_TIMEOUT_US`, default 2000) is hit. `UUIDV7_DAEMON_NO_RETRY=1`
errors on the first failure instead of retrying. Local generation happens only when **no**
daemon answers the socket (the normal standalone mode) — that's not a fallback.

Both CLIs pick the daemon socket in this order:

1. `UUIDV7_SOCK`, if set.
2. An installed system service's socket, if its file exists: `/run/uuidv7/uuidv7.sock`
   on Linux, `/var/run/uuidv7/uuidv7.sock` on macOS, `%ProgramData%\uuidv7\uuidv7.sock`
   on Windows (`UUIDV7_SYSTEM_SOCK` overrides the path). It is used only if nobody but an
   administrator, the service or you could have put it there: on Linux and macOS its
   directory must be a real directory owned by root or you that group and other cannot
   write; on Windows the directory and the socket must be owned by a system account,
   Administrators or you. Otherwise the CLI says it is ignoring it and goes on.
3. The per-user daemon socket, `uuidv7.sock` in the per-user state directory.
4. No daemon: the per-user counter file.

If a trusted system socket refuses connections (the service crashed and left its socket
file), the request fails rather than going to the per-user daemon or the file, because
other processes draw from the service. The service manager restarts it; meanwhile the
first 3 such requests in a row exit 75 with "no service on this request, restarting;
please try again", and later ones exit 1 saying the service is not running. The count is
kept in the per-user state directory and resets when the service answers again.
Concurrent refused requests can each read the same count, so it is approximate.

The system service runs as `uuidv7 --daemon --service`. Its socket is open to every
local user, so in service mode the daemon answers `+++` (shut down), `r` (restart) and `l`
(log stats) with `ERR` and leaves stopping and restarting to the service manager; status
(`s`, `sj`) and everything else work as usual. Under systemd socket activation
(`LISTEN_FDS`/`LISTEN_PID`) the daemon adopts the socket systemd hands it and leaves the
socket file in place when it stops.

It's a line-based protocol (newline-terminated, no spaces), so it's `nc -U`-friendly:

```
<empty>     one compact UUID            c<N>     N UUIDs
-           hyphenated                  tn<ns>   explicit nanosecond time
tm<ms>      explicit millisecond time   *        ephemeral (with tn/tm): isolated
R<n>        retry attempt # (telemetry)   W<us>    microseconds waited (telemetry)
example: c5-tm1700000000000

PING -> OK   s -> status (text)   sj -> status (JSON)   l -> log stats
r -> restart (re-exec, zero-downtime)   +++ -> shutdown   h or ? -> help
handshake (no newline): SYN(0x16) -> SYNACK(0x16 0x06) -> ACK(0x06)
```

Guards: batch capped at `UUIDV7_MAX_BATCH` (default 1000); request lines ≤ 64 bytes;
explicit timestamps more than 1 s in the future are rejected unless `*` (ephemeral) is
given. Activity (start / restart / shutdown / stats / errors) is logged as **JSONL** —
one JSON object per line, every byte escaped, so the log is `jq`-friendly and
injection-proof. Log location: `$XDG_STATE_HOME/uuidv7/uuidv7.log`, else
`~/Library/Logs/uuidv7.log` on macOS, else `~/.local/state/uuidv7/uuidv7.log`.

## Performance

Single-threaded, in-process generation sustains **~490,000 unhyphenated UUIDv7/s
(~2.0 µs each)**. It's syscall-bound, not compute-bound: every UUID does a
`clock_gettime` for the timestamp and — on each new-nanosecond tick — a
`getrandom`/`getentropy` to random-seed the 54-bit counter, so ~2 syscalls/UUID is the
floor. The benchmark also verifies its output is strictly increasing (unique + sorted)
and valid (`ver=7`, `variant=10xx`).

Measured on an **Apple M4 Max** (12P+4E, 128 GB), macOS 26.5, LuaJIT 2.1. Reproduce:

```sh
bench/uuidv7_bench            # default 2,000,000
bench/uuidv7_bench 1000000    # custom count
```

(The daemon adds UDS round-trip overhead per request, but batching — `c<N>` — amortizes
it, so a single `c1000000` request produces a million at close to the in-process rate.)

## Install

### Nix (flake)

```sh
nix run github:pmarreck/uuidv7
nix profile install github:pmarreck/uuidv7
```

### Manual

Put `bin/` on your `PATH`. Requires `luajit` on your `PATH`.

### Machine-wide service (Linux, systemd)

Nothing is installed automatically. On NixOS, import the flake's module and enable it:

```nix
{
  imports = [ uuidv7.nixosModules.default ];
  services.uuidv7.enable = true;
}
```

Elsewhere, copy `contrib/systemd/uuidv7.socket` and `uuidv7.service` to
`/etc/systemd/system/` (edit `ExecStart` if `uuidv7` is not in `/usr/local/bin`) and run
`systemctl enable --now uuidv7.socket`. systemd creates the root-owned `/run/uuidv7/`
with a socket every user can reach, and starts the service on the first request. The
service runs as a dynamic user with its counter in `/run/private/uuidv7-state` (RAM, kept
until reboot). systemd restarts a crashed service up to 3 times a minute; past that it
stays failed until an administrator runs `systemctl reset-failed uuidv7.service
uuidv7.socket` and starts the socket again. `nix build .#checks.x86_64-linux.service-vm`
boots a NixOS VM (needs KVM) and checks all of this with two users. The macOS (launchd) and
Windows services are not built yet.

## Development

```sh
direnv allow      # or: nix develop
./test            # run the suite
nix flake check   # hermetic CI check (what Mechatron Prime CI runs)
UUIDV7_WINDOWS_HOST=host ./test-windows   # full ./test on a real Windows machine over SSH
```

`./test-windows` builds the flake's static Windows LuaJIT (`packages.x86_64-linux.luajit-windows-x86_64`,
which a flake check confirms imports only `kernel32.dll` and `msvcrt.dll`) and cross-compiles
`uuidv7z.exe`/`uuidv7.dll`, copies them with the source tree to the host's `%TEMP%`, and runs
`./test` there under Git for Windows' Bash. The host needs key-based OpenSSH with `cmd.exe` as
its default shell.

`./test` is the single entry point. Besides the Zig unit tests (Debug and ReleaseFast)
and the injected-clock suite, it runs two differential suites with the LuaJIT code as
the oracle: `tests/uuidv7_differential_test` loads the Zig shared library through
LuaJIT's FFI and compares every C ABI function against `lib/uuidv7_core.lua` on edge
cases and seeded random samples, and `tests/uuidv7z_cli_test` compares the two CLIs'
exit codes and output; `tests/uuidv7z_daemon_test` runs `uuidv7z` against a real
daemon and against a stub daemon that refuses every request. It also runs the original eight suites: the JSON writer, the core generator, the RFC bit-layout
contract, the daemon black-box test (which starts a real daemon and drives it — no
sleeps; it synchronizes on the daemon's readiness line and on stdout EOF), timestamp
extraction, the daemon retry / no-silent-fallback policy, a **load test** (many parallel
clients; gates on correctness invariants only — zero duplicates, strictly-ascending
per-connection streams, client↔server count reconciliation, no crashes — never on
timing), and a **fuzz test** (hostile/malformed/partial protocol input; seeded and
reproducible). All of these run on Windows too, along with `tests/uuidv7_windows_test`.
Everything also runs under `nix flake check`,
which Mechatron Prime CI (the
project's continuous-integration service) builds for every push. Raw throughput/latency lives in `bench/uuidv7_bench`, kept out of the
pass/fail suites so loaded CI never makes them flaky.

## Layout

```
bin/uuidv7                  thin CLI (also `--daemon`); auto-uses a running daemon
lib/uuidv7_core.lua         generation core: bit layout + counter backends (single source of truth)
lib/uuidv7_daemon.lua       the UDS daemon (poll loop, protocol, stats, JSONL log, re-exec)
lib/uuidv7_client.lua       UDS client (CLI fast-path + test driver)
lib/uuidv7_json.lua         minimal, escape-everything JSON encoder
tests/uuidv7_{json,test,layout,daemon,extract,fallback,load,fuzz}_test   the eight original suites
tests/uuidv7_clock_test                       injected coarse/backward clock ordering
tests/uuidv7_concurrency_test                 concurrent local CLI processes stay unique and ordered
tests/uuidv7_windows_test                     Windows CLI contract (not applicable elsewhere)
tests/uuidv7_differential_test                Zig C ABI vs the LuaJIT core
tests/uuidv7z_cli_test                        uuidv7z CLI vs the LuaJIT CLI
tests/uuidv7z_daemon_test                     uuidv7z as a daemon client (real daemon + refusing stub)
tests/uuidv7_stub_daemon.lua                  stub daemon with a fixed reply, for client tests
tests/uuidv7_testsh.lua                       runs the suites' POSIX command lines on every OS
tests/uuidv7_service_mode_test                --service refusals and systemd socket activation
contrib/systemd/uuidv7.{socket,service}       machine-wide service units
nix/module.nix, nix/service_vm_test.nix       NixOS module and its VM test
alternates/uuidv7.{bash,sh}                   pure-bash / POSIX-sh references (not installed)
src/uuidv7.zig              pure Zig core (port of lib/uuidv7_core.lua)
src/ffi.zig, include/uuidv7.h   C ABI
c/uuidv7z.c                 C CLI over the C ABI
build.zig, build.zig.zon    Zig build graph
build, build-all            host build + publish; cross-compile and verify all targets
flake.nix                   dev shell, both packages, and the CI check
test                        the complete test entry point
```

The `alternates/` implementations are earlier takes kept for lineage/comparison. They
are not installed.

## License

MIT © Peter Marreck
