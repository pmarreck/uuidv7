# UUIDv7 wire-format review

Reviewed December 4, 2026 by Codex. The baseline is commit `1bb8896` with the
working-tree state-directory repair. The review covers both encoders, timestamp
extraction, counter transitions and entropy policy against RFC 9562. The
native CLI witnesses below used the Linux/AMD64 ReleaseFast build.

## Layout retained by owner decision

Both implementations put Unix epoch milliseconds in the first 48 bits, version
7 in the version field, and variant `10` in its assigned field. A UUID parser
therefore recognizes the output as UUIDv7 and can recover the standard
millisecond timestamp. The project retains the full 20-bit integer
nanosecond-within-millisecond value across `rand_a` and the top of `rand_b`,
leaving a 54-bit counter. This preserves lexicographic ordering across
nanosecond values and lets the project recover its own encoded timestamp
exactly. During a clock rollback the counter may use a logical timestamp, so
extraction gives the encoded time. [Zig encoder](src/uuidv7.zig) ·
[LuaJIT core](lib/uuidv7_core.lua) ·
[RFC 9562 §5.7](https://www.rfc-editor.org/rfc/rfc9562.html#section-5.7)

## Findings

### RFC-01. The timestamp fraction exceeds the UUIDv7 limit

**High confidence, reproduced.** Sections 5.7 and 6.2 cap the optional timestamp
fraction at 12 bits in `rand_a` to leave room for entropy. Both encoders use 20
bits, with the final eight in `rand_b`. For a time 456,700 ns into a millisecond,
the native CLI emitted `rand_a=0x6f7`; RFC Method 3 with 12 bits yields
`floor(456700 * 4096 / 1000000) = 0x74e`. The layout is recognizable as version
7 and diverges from its generation rules. Pursue an interoperable UUIDv7
encoding and an explicit decoding story for existing values as a separate
change. [RFC 9562 §6.2](https://www.rfc-editor.org/rfc/rfc9562.html#section-6.2)

### RFC-02. Sequential values in one tick share a random seed

**High confidence, source-established.** A new nanosecond tick uses a
CSPRNG when available and seeds 53 bits of the 54-bit region. Subsequent
allocations at the same effective tick increment it by one, including when the
clock rolls back. Those values have correlated suffixes and receive no fresh
random bits. A 54-bit dedicated counter exceeds the RFC guidance of at most 42
bits for Method 1. Method 2 allows incrementing by one when guessability is
acceptable. The existing clock-derived fallback is an explicit emergency
policy and emits a warning by default. Document the predictability and decide
counter/entropy allocation as part of compliance work.
[RFC 9562 §§6.2](https://www.rfc-editor.org/rfc/rfc9562.html#section-6.2) ·
[§6.9](https://www.rfc-editor.org/rfc/rfc9562.html#section-6.9)

### RFC-03. The monotonic guarantee applies to the live stream

**High confidence, reproduced for explicit backfill.** An explicit older
timestamp intentionally yields an earlier UUID and replaces the same stored
counter state. The native CLI returned a smaller value when called with
`1645557742000456701` and then `1645557742000456700`. Source inspection
also shows that an exhausted explicit-timestamp counter reseeds in the
lower half of the same tick. That rollover can break sorting and can revisit
values if the tick's counter space has already been issued. Resolve how
backfill interacts with live ordering and guard explicit exhaustion as part
of the compliance work. [RFC 9562 §§6.1](https://www.rfc-editor.org/rfc/rfc9562.html#section-6.1) ·
[§6.2](https://www.rfc-editor.org/rfc/rfc9562.html#section-6.2)

### RFC-04. Timestamp extraction accepts any 128-bit hexadecimal value

**High confidence, reproduced.** Both extractors count hexadecimal digits
and ignore dashes anywhere. They do not check the version or variant. The
native CLI successfully extracted a number from the RFC's Appendix A.3
UUIDv4 vector. The Appendix A.6 UUIDv7 vector decoded to the expected
`1645557742000` milliseconds. Canonical hex-and-dash output is available as
`--hyphen`; compact output is this CLI's default convenience form. Both CLIs
warn on nanosecond extraction unless explicitly muted, because only this
project's encoding supports that interpretation. Test
foreign UUIDs, wrong variants, wrong versions and malformed dash placement
when designing a strict v7 extraction mode. [RFC 9562 §4](https://www.rfc-editor.org/rfc/rfc9562.html#section-4) ·
[Appendix A.6](https://www.rfc-editor.org/rfc/rfc9562.html#appendix-A.6)

## Verification boundary

The Linux CLI witnesses used a disposable state directory with daemon routing
disabled. The RFC vector, the fraction computed from the RFC formula, and the
observed ordering reversal provide independent checks. The LuaJIT and Zig
differential tests establish parity, including for the custom layout. This
review did not change the encoding or attempt to infer the meaning of the
random fields in an arbitrary producer's UUIDv7.
