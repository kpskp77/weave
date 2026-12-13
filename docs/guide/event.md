# `<weave/event.hpp>` — Event and Pulse

English | [简体中文](../zh/guide/event.md)

```cpp
class Event { void wait(); bool wait(duration); void set(); void clear() noexcept;
              bool is_set() const noexcept; };
class Pulse { void wait(); bool wait(duration); void fire();
              std::uint64_t generation() const noexcept; };
```

The subtle part: `Event::set()` snapshots its waiters — a `clear()` immediately after does not
un-wake them. `Pulse::wait()` never sees a fire that happened before it; there is nothing to
"consume". The bounded overload returns `true` when released by the signal and `false` when the
timeout expired; a non-positive bound never suspends (an already-set `Event` still answers `true`).
A cancelled task still gets `CancelledError` there, never a `false`.
