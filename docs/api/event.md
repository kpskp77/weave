# Event

**Header:** `<weave/event.hpp>`

`Event` is a **sticky** flag: `set()` latches it, every waiter returns, and it stays set until
`clear()`. `Pulse` is a **pure edge**: `fire()` releases exactly the waiters present at that instant
and stores nothing. Use `Event` when the wait is about a condition ("the reset has been released"),
and `Pulse` when it is about an occurrence ("an RTL clock edge happened").

## At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Event()` | no | — | — |
| `Event::wait()` | queued, until set | yes | `CancelledError` |
| `Event::wait(duration)` | queued, at most `d` | yes | `CancelledError`; returns `false` on timeout |
| `Event::set()` | no | — | — |
| `Event::clear()` | no | — | never throws |
| `Event::is_set()` | no | — | never throws |
| `Pulse()` | no | — | — |
| `Pulse::wait()` | yes, until fired | yes | `CancelledError` |
| `Pulse::wait(duration)` | yes, at most `d` | yes | `CancelledError`; returns `false` on timeout |
| `Pulse::fire()` | no | — | — |
| `Pulse::generation()` | no | — | never throws |

Both waits are leaf waits: they are legal outside a task context (an ownerless testbench wait) and
are listed in `debug::snapshot().ownerless_waiters`. An ownerless wait cannot be cancelled. Copies
of a handle share the same event object; `Event` and `Pulse` are not thread-safe and are meant for
processes of one simulation.

Multiple waiters on one `Event` or `Pulse` are independent. Cancelling one queued `wait()` ends
only that wait: its task throws `CancelledError`, its registration and wake event are removed, and
the other waiters stay queued until the next `set()` or `fire()`. One waiter's timeout expiring
likewise does not release or cancel the others.

Cancellation belongs to the waiting task, not to the event object. This holds for any weave wait
inside a task, including a C++ `sv::Edge::wait`; a SystemVerilog-side wait has no task identity
and therefore no cancellation leg.

## Same-slot competition

A **time slot** is the granularity at which the backend exposes simulation time: SystemVerilog
keeps an event's `triggered` flag true for the whole slot, while SystemC scopes it to the current
delta cycle. The legs of a wait cannot be ordered below that granule: a trigger, a timeout and a
cancellation that arrive at the same simulation time collide. When two legs of one wait land in
the same slot, the backend resolves the tie with a fixed precedence: cancellation first, then the
event leg, then timeout. The wait reports only the winner.

`Event` and `Pulse` isolate waits from stale triggers by giving each wait its own one-shot backend
wake event. `set()` and `fire()` snapshot the wake ids registered at that instant and trigger only
those ids; a waiter registered later gets a new id, and an old trigger has nothing to attach to.
After waking, the waiter unlinks and destroys its id, so the backend's event-hit check can only
see a trigger that hit this wait. This removes shared slot history, not the tie rule above: when
this wait's own event trigger and its timeout land in the same slot, the event still wins and
`wait(duration)` returns `true`; a cancellation in that slot still beats both and throws
`CancelledError`.

`sv::Edge` takes the other option: all waiters share one persistent backend event id, and the
event-hit check reads that id's slot-sticky trigger flag. Its wake path is still per waiter, so a
fire before the wait does not wake a later waiter, and the fixed precedence still applies; but the
hit decision is scoped to the slot, not to one wait. See
[SystemVerilog: edge semantics](sv.md#edge-semantics) for the boundary view.

## `Event`

```cpp
class Event {
 public:
  Event();

  void wait();
  bool wait(duration timeout);
  void set();
  void clear() noexcept;
  bool is_set() const noexcept;
};
```

`wait()` returns immediately when the flag is set; otherwise it blocks until a `set()` or until the
task is cancelled. There is no "consume" operation: many waiters can pass on one `set()`, and a
`wait()` that arrives after the `set()` still returns immediately while the flag is set.

`set()` **snapshots the current waiters**, makes the flag observable, and wakes that snapshot. A
`clear()` issued after `set()` does not retract the wakeup: a waiter woken by the `set()` returns
normally even if the flag is already false again when it runs. This is the event's edge behaviour —
the state change is the notification, not the flag value at wake time.

`clear()` and `is_set()` are non-suspending queries/writes and may be called from any context,
including a done callback. `clear()` is idempotent.

`wait(timeout)` is the bounded form:

- flag set → returns `true` without suspending;
- `timeout <= 0` and flag clear → returns `false` immediately (a query, no yield);
- otherwise suspends and returns `true` if woken by `set()`, `false` if the deadline expires first.

A positive timeout is rounded **up** to the backend tick, so a timeout shorter than one tick waits
one tick. Both `wait` forms throw `CancelledError` if the owning task is cancelled while queued;
the wait registration is removed before the exception leaves, so no stale waiter remains.

### Reuse

The same `Event` can gate several rounds of work, but the flag must be cleared between rounds if
the next round must wait. `set()` is cheap and idempotent; calling it twice delivers one wakeup per
waiter per `set()`. An `Event` used as a one-shot start gate is usually left set for the rest of the
run.

## `Pulse`

```cpp
class Pulse {
 public:
  Pulse();

  void wait();
  bool wait(duration timeout);
  void fire();
  std::uint64_t generation() const noexcept;
};
```

`Pulse` never latches. `fire()` releases the waiters that are registered at that instant; a `wait()`
registered afterwards blocks until the next `fire()`. A `fire()` with no waiter is simply lost — this
is the intended semantics, not a bug, and it is why the ordering rule below matters.

- `wait()` blocks until the next `fire()`.
- `wait(timeout)` blocks at most `timeout`; `timeout <= 0` returns `false` without suspending, even
  if a fire happens at the same simulation instant (no zero-time listen).
- `generation()` returns the number of `fire()` calls so far. It is monotonic and never reset. It is
  a diagnostic aid: a waiter can record the generation before queueing and verify afterwards that at
  least one fire happened. Do not use it for arithmetic that assumes no wrap; a `uint64_t` count is
  not simulation time.

Because `Pulse` loses fires, a consumer must be parked before the producer fires. Order the two
sides with an `Event` (the producer sets "consumer ready") or a preceding blocking point, never with
a `#delay` assumption.

`Pulse` is the right primitive for a hardware-style notification: an interrupt line, a valid strobe,
an RTL clock edge forwarded from SV. `Event` is the right primitive when a late waiter must still
see that the condition happened.

## Example

```cpp
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(event_demo) {
  Event released;  // sticky: a late waiter still passes
  Pulse edge;      // edge: only the waiters present are released
  int seen = 0;

  Task watcher = create_task("watcher", [&] {
    sleep(1_ns);
    ++seen;
    released.set();
  });

  // The wait returning proves the watcher passed its sleep and published the state.
  released.wait();
  watcher.await();  // setting and landing are separate

  if (seen != 1) throw std::logic_error("event_demo: watcher did not run");
  if (!released.is_set()) throw std::logic_error("event_demo: event did not stay set");

  // With no waiter, a fire is lost; generation() still counts it.
  edge.fire();
  if (edge.generation() != 1) throw std::logic_error("event_demo: fire not counted");
  if (edge.wait(0_fs)) throw std::logic_error("event_demo: pulse must not latch");
}
```

## Failures

| Operation | Condition | Result |
|---|---|---|
| `Event::wait()`, `Event::wait(d)` | owning task cancelled while queued | `CancelledError` |
| `Event::wait(d)` | deadline expires first | returns `false` |
| `Pulse::wait()`, `Pulse::wait(d)` | owning task cancelled while queued | `CancelledError` |
| `Pulse::wait(d)` | deadline expires first | returns `false` |

No `Event` or `Pulse` operation throws `std::logic_error`; the types have no protocol preconditions.
A wait entered from inside an `import "DPI-C"` is still owned and cancellable for a task, but the
`CancelledError` must be caught before the import returns: no exception may leave an import. See
[architecture](../architecture.md#blocking-outside-the-task-wait-graph-and-under-simulator-frames).

## Related

- [Lock](locks.md) — mutual exclusion and condition variables.
- [Queue](queue.md) — the queue primitives are built on the same event machinery.
- [SystemVerilog](sv.md) — `sv::Edge` / `weave_edge`, the cross-language edge, and the
  SystemVerilog-only `weave_notify`.
- [Concepts: events](../concepts.md#events-come-in-three-flavours).
