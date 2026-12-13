# `<weave/time.hpp>` — time

English | [简体中文](../zh/guide/time.md)

```cpp
class duration { /* int64 femtoseconds */ };
namespace literals { operator""_fs/_ps/_ns/_us/_ms/_s; }
duration operator+ - * / ...;                 // Overflow throws; float operands deleted
class time_point { ... };                     // Deadline: duration since simulation start
time_point now() noexcept;
void wait_until(time_point deadline);         // Absolute deadlines need time_point(duration)
```

The subtle part: `wait_until` with an expired deadline returns **without suspending** — not even a
zero-time yield; write `sleep(0)` when you mean "let someone else run". Non-positive durations
passed to `sleep`/`wait_for` clamp to zero ticks, which still yields once.

`now()` returns a `time_point`, and `time_point`'s duration constructor is explicit: `wait_until(5_ms)`
does not compile, `wait_until(now() + 5_ms)` and `wait_until(time_point(5_ms))` both do. Subtracting
two time points yields the elapsed `duration`, so `now() - start` measures while `deadline - now()`
is the remaining time.
