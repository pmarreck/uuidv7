# uuidv7 intent

Status: provisional. Drafted from the README and the 2026-10-06 kickoff request;
the open questions below still need answers from the BDFN (Benevolent Dictator For Now).

## Purpose and users

A small, fast generator of time-ordered UUIDv7 identifiers for people and services that
need time-ordered identifiers (database keys, record and audit IDs). It runs as a
CLI, an optional local daemon and, once the Zig port lands, as a library with a
C ABI that other programs can embed.

## Desired outcomes

- Values carry the standard UUIDv7 version, variant and Unix milliseconds.
  The retained nanosecond layout diverges from RFC 9562 as documented in
  [CODE_REVIEW.md](CODE_REVIEW.md).
- Values from one machine are strictly increasing and unique, including when the
  clock is coarse (1 ms or 100 ns resolution) or steps backward.
- The encoded timestamp is recoverable (`--extract-timestamp-ms/-ns`), with
  nanosecond precision for values this tool produced.
- The tool and its test suite work on Linux, macOS and Windows.
- A Zig implementation (pure core, C FFI, C CLI) produces byte-identical output
  to the LuaJIT implementation for identical inputs, with the LuaJIT version
  acting as the independent oracle in differential tests.

## Scope and non-goals

- In scope: generation, ordering guarantees, timestamp extraction, CLI and
  daemon parity between the default Zig/C implementation and portable LuaJIT,
  and cross-compiled Zig builds for macOS aarch64,
  Linux aarch64/x86_64 and Windows aarch64/x86_64.
- Not in scope without a separate decision: package publishing, GitHub
  releases, a wasm32 integration for JavaScript consumers (feasibility note only).

## Constraints

- Only LuaJIT is required at runtime for the LuaJIT implementation.
- Cryptographically secure randomness wherever the OS offers it; any insecure
  fallback must warn loudly.
- Default LuaJIT behavior must not change when adding test seams.

## How success is verified

- `./test` runs every suite and fails if any fails.
- Per-OS verification is reported by method: a real run, CI, emulation, or only
  cross-compilation. A build alone never counts as "works".
- Differential tests compare the Zig and LuaJIT implementations; checks the Zig
  side did not author (round-trip, RFC 9562 bit layout, sorted-sweep ordering)
  are preferred.

## Decisions

- Default implementation (2026-12-04). Both implementations expose the
  `uuidv7` command and a shared daemon protocol. `CANONICAL_IMPL` selects Zig/C
  by default. The LuaJIT script provides a portable alternative.
- UUID layout (2026-12-04). Retain exact nanosecond extraction and live ordering
  with the existing 20-bit fraction. Defer full RFC 9562 generator compliance.
- Ordering goal (BDFN, 2026-10-14): monotonicity across the entire machine, so
  both implementations share one counter and the Zig CLI uses a running daemon.
- Windows gets the daemon (BDFN, 2026-10-14): Winsock AF_UNIX sockets and WSAPoll,
  with a Windows-compatible restart mechanism.
- Counter scope (BDFN, 2026-10-15): one counter per user account now, at a fixed path
  rather than one taken from the environment; ordering across user accounts comes
  later, after a separate plan (a system service or an admin-created shared group file).
- State stays in RAM (BDFN, 2026-10-19): no per-call writes to physical disk, so the
  state lives in a per-user directory in /tmp (tmpfs or a RAM disk on the target machines) and
  does not survive a reboot.

## Open questions

- When the OS secure random source fails: refuse to generate, or warn and seed
  the counter from the clock? (Ordering is unaffected either way.)

See [PLAN.md](PLAN.md) for current work.
- Direction and done criteria: [intents/three_os_and_zig_port.md](intents/three_os_and_zig_port.md)
