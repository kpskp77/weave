# Time

**Header:** `<weave/time.hpp>`

Simulation time in weave is a signed 64-bit count of **femtoseconds**. `duration` is a span,
`time_point` is an absolute instant since the simulation epoch (`t = 0`), and `now()` reads the
backend clock. All deadlines and timeouts in the API are expressed with these two types, so a delay
never crosses the API as a bare integer in an unknown unit.

## At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `duration(int64_t fs)` | no | — | — |
| `duration::count()` | no | — | — |
| `duration` `+ - * /` (integer) | no | — | `std::overflow_error`, `std::domain_error` |
| `duration` comparisons | no | — | — |
| Literals `_fs` … `_s` | no | — | compile error when out of range |
| `time_point(duration)` | no | — | — |
| `time_point` `+ -` and comparisons | no | — | `std::overflow_error` |
| `time_point time_since_epoch()` | no | — | — |
| `now()` | no | — | never throws |
| `wait_until(time_point)` | yes | yes (owning task) | `CancelledError` |

`wait_until` is a leaf wait: it may be called from an ownerless process (a testbench process) as
well as from a task. An ownerless `wait_until` cannot be cancelled.

## `duration`

```cpp
class duration {
 public:
  constexpr explicit duration(std::int64_t fs = 0);
  constexpr std::int64_t count() const;  // femtoseconds

  constexpr duration& operator+=(duration rhs);
  constexpr duration& operator-=(duration rhs);
  constexpr duration& operator*=(std::int64_t k);
  constexpr duration& operator/=(std::int64_t k);
};
```

`duration(n)` is the raw-count door: `n` is femtoseconds, so it is there for interop with a value
already measured in fs, not for everyday code — spell the unit at the call site (`300_ns`,
`n * 1_fs`). Zero needs no unit: `duration{}`.

A duration is a **signed** span. `d1 - d2` may be negative, which is legal and useful for offsets;
a negative duration handed to `sleep`, `wait_for` or a bounded `wait` is treated as zero ticks
elsewhere in the API. The type never wraps:

- `+`, `-`, unary `-`, `*` and `/` throw `std::overflow_error` when the result leaves
  `[INT64_MIN, INT64_MAX]` femtoseconds.
- Division by zero throws `std::domain_error`; the ratio form `d1 / d2` also throws it.
- All operators are `constexpr`, so an overflow in a constant expression is a **compile error**,
  not a runtime one.
- Floating-point scaling is deleted at compile time: `d * 1.5` does not compile. Use an integer
  ratio (`n * d / 8`) so both sides compute the same value.

Free operators mirror the compound forms:

```cpp
constexpr duration operator+(duration, duration);
constexpr duration operator-(duration, duration);
constexpr duration operator-(duration);
constexpr duration operator*(duration, std::int64_t);
constexpr duration operator*(std::int64_t, duration);
constexpr duration operator/(duration, std::int64_t);  // duration
constexpr std::int64_t operator/(duration, duration);  // integer quotient
constexpr bool operator==(duration, duration);  // and != < > <= >=
```

`duration / duration` returns an integer quotient, truncating toward zero (`1_us / 100_ns == 10`).
It is a count of multiples, not a duration, hence the different return type. `duration` comparisons
compare the spans directly; there is no implicit conversion from `duration` to `time_point`.

### Representable range

The ceiling is `INT64_MAX` femtoseconds, about 2 h 33 min 43 s of simulation time. The literal
operator rejects an out-of-range value at compile time; these are the largest accepted literals:

| Literal | Largest value |
|---|---|
| `_fs` | `9223372036854775807_fs` |
| `_ps` | `9223372036854775_ps` |
| `_ns` | `9223372036854_ns` |
| `_us` | `9223372036_us` |
| `_ms` | `9223372_ms` |
| `_s` | `9223_s` |

All literal operators are in `weave::literals`. They are `constexpr` and take an unsigned integer,
so a negative span is spelled with unary minus — `-5_fs` is `-(5_fs)` — never by handing a negative
value to a literal operator.

## `time_point`

```cpp
class time_point {
 public:
  constexpr time_point() = default;  // epoch, t = 0
  constexpr explicit time_point(duration since_epoch);
  constexpr duration time_since_epoch() const;

  constexpr time_point& operator+=(duration d);
  constexpr time_point& operator-=(duration d);
};
```

The converting constructor is **explicit**: a duration is a delay, and turning `5_ms` into "t = 5 ms"
silently would invert the meaning the two types exist to keep apart. Write:

```cpp
wait_until(now() + 5_ms);        // a deadline 5 ms from now
wait_until(time_point(5_ms));    // the absolute instant t = 5 ms
```

Free operators mirror the compound forms:

```cpp
constexpr time_point operator+(time_point, duration);
constexpr time_point operator+(duration, time_point);
constexpr time_point operator-(time_point, duration);
constexpr duration operator-(time_point, time_point);  // elapsed span, may be negative
constexpr bool operator==(time_point, time_point);  // and != < > <= >=
```

`time_point - time_point` yields the elapsed `duration` (possibly negative); `time_point ± duration`
yields another instant. Comparisons are defined on the instant. Both `+`/`-` and the compound forms
throw `std::overflow_error` if the underlying femtosecond count overflows.

## `now()`

```cpp
time_point now() noexcept;
```

Reads the backend clock at the backend tick (1 ps on both shipped backends). The clock is clamped to
be **monotonically non-decreasing**: a failed backend query is frozen at the last observed value
(`0` before the first success), and a value that would exceed `INT64_MAX` saturates at it. `now()`
never throws and never suspends, so it is callable from any context, including diagnostics and done
callbacks.

The resolution is the backend tick: consecutive statements between two blocking points observe the
same `now()`, because the simulator's time does not advance while the current process runs. Reading
the clock twice around a `sleep` observes the elapsed tick time, not the wall-clock time the host
spent.

## `wait_until()`

```cpp
void wait_until(time_point deadline);
```

Suspends the caller until backend time reaches `deadline`. It is the absolute-deadline form of
`sleep`: `wait_until(now() + d)` and `sleep(d)` land on the same tick. A deadline at or before
`now()` returns **without suspending** — not even a zero-time yield. Use `sleep(0_fs)` when the intent
is to hand control to another ready task.

`wait_until` is event-based and a leaf wait, so it is legal outside a task context. For an owning
task, a cancellation armed while it waits is delivered as `CancelledError` at this call.

## Example

```cpp
#include <cstdint>
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(pacing_demo) {
  const duration period = 100_ns;
  const duration total = 8 * period;

  // A deadline is a time_point, not a duration.
  const time_point deadline = now() + total;

  int ticks = 0;
  while (now() + period <= deadline) {
    wait_until(now() + period);
    ++ticks;
  }

  // Each iteration suspends for exactly one period: 800 ns / 100 ns = 8.
  if (ticks != 8) throw std::logic_error("pacing_demo: expected 8 periods");
}
```

## Failures

| Operation | Condition | Result |
|---|---|---|
| `duration` arithmetic | result outside `int64` femtoseconds | `std::overflow_error` |
| `duration` division | divisor `0` | `std::domain_error` |
| `duration` literal | value outside `int64` femtoseconds | compile error |
| `wait_until` | task cancelled while waiting | `CancelledError` (owning task only) |

Under simulator frames — a blocking call made from inside an `import "DPI-C"` — the wait is still
owned and cancellable, but the `CancelledError` must be caught before the import returns: no
exception may leave an import. See [architecture](../architecture.md#suspension-outside-weave-foreign-blocking-and-ownerless-waits).

## Related

- [Tasks](task.md) — `sleep`, cancellation and terminal states.
- [Concepts: time](../concepts.md#time-is-simulation-time) — the model behind simulation time.
- [asyncio](../asyncio.md) — `loop.time()` and `loop.call_at` correspondence.
