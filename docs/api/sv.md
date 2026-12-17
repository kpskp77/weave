# SystemVerilog

**Headers:** `<weave/sv.hpp>`, `sv/weave_pkg.sv`

The SystemVerilog surface. `sv::Edge` on the C++ side and `weave_edge` on the SystemVerilog side
are the cross-language binding: both name the same event, which either language can fire and wait
on. The package `weave_pkg` supplies the bootstrap task `weave_run`, the classes `weave_edge` and
`weave_notify`, the femtosecond unit constructors and `weave_now()`. A testbench imports the package
and touches nothing else. `weave_notify` is SystemVerilog-only; it has no C++ handle and no name
binding.

Public and private is spelled by the name: a testbench-facing identifier carries no trailing
underscore and no `weave_sv_` prefix (`weave_run`, `weave_edge`, `weave_ns`, `weave_now`), every
other identifier — package variable, function, task, class member — ends in exactly one, and a class
member is additionally `local`. `weave_sv_*` marks the DPI symbol table, private on both sides of
the boundary.

`sv::Edge` and `weave_edge` follow the semantics of a native SystemVerilog `event` (`->e` / `@e`)
more closely than those of [`Pulse`](event.md#pulse): **nothing is latched**, so a `fire()` that
happens before the peer waits is lost. An edge is shared by name: one name is one backend event
for the whole run, both languages see the same event, and it is not a per-object wait primitive.
Every handle with the same name refers to that edge; it is never destroyed, and it has no
`close()`, no `generation()` counter, and no per-object lifecycle. (`Event` latches and allocates a
fresh wake event per waiter, so it has no stable id to hand to a testbench.)

`sv::Edge` is a cross-language bound event channel, not an object-owned wait primitive: every
waiter shares the edge's one persistent event. A C++ `sv::Edge::wait` is cancellable with its
owning task, and cancellation affects only that waiter just as it does for [`Event` and
`Pulse`](event.md), because cancellation belongs to the task rather than to the primitive. A
SystemVerilog-side wait has no cancellation leg. `weave_notify` is object-owned but
SystemVerilog-only: it has no task identity and no cancellation channel either. On the
SystemVerilog side, neither `wait_edge` nor `wait_notify` can be cancelled.

## Edge semantics

`sv::Edge` and `weave_edge` use the backend's native slot-level event semantics instead of the
per-wait isolation of [`Event` and `Pulse`](event.md#same-slot-competition). An edge has one
persistent backend event id, shared by all waiters. A fire before a wait is still lost: waking
depends on the waiters registered in the backend at fire time, not on the sticky flag. After a
waiter wakes, the event-hit check reads that shared event's slot-sticky `triggered` flag
(`sc_event::triggered()` in SystemC, `event.triggered` in SystemVerilog), so the hit decision is
scoped to the slot. Cancellation beats a fire in the same slot; a fire and a timeout in the same
slot return a hit. A caller cannot tell their order inside a slot or count fires. The edge has no
per-wait generation counter; a caller that must reconcile missed events uses
[`Pulse::generation()`](event.md#pulse) or [`weave_notify::generation()`](#weave_notify).

This is the trade for the stable cross-language id: one name is one event for the whole run, both
languages can fire and wait on it, and no per-wait event is allocated.

## At a glance

| C++ | SystemVerilog | Suspends | Cancellable |
|---|---|---|---|
| `sv::Edge e{"clk"}` | `weave_edge e = new("clk")` | no | — |
| `e.fire()` | `e.fire()` | no | — |
| `e.wait()` | `e.wait_edge()` | yes | yes (C++ task) |
| `e.wait(10_ns) -> bool` | `e.wait_edge_for(weave_ns(10), hit)` | yes, bounded | yes (C++ task) |
| `e.bound()` | `e.valid()`, `e.name()` | no | — |

SystemVerilog-only symbols:

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `weave_run(status)` | yes, until the root task lands | no | none; `status` reports the landing |
| `weave_s/ms/us/ns/ps/fs(n)` | no | — | out-of-range count ends the run (`$fatal`) |
| `weave_now()` | no | — | never fails |
| `weave_notify p = new()` | no | — | — |
| `p.notify()` | no | — | no-op on a closed notification |
| `p.wait_notify()` | yes, until notified or closed | no | returns on a close |
| `p.wait_notify_for(d, hit)` | yes, bounded | no | `hit` reports notify/close vs. expired bound |
| `p.generation()` | no | — | — |
| `p.is_closed()` | no | — | — |
| `p.close()` | no | — | idempotent |

No SV-side wait is cancellable: a testbench process has no weave task identity to cancel, so a
bound (`wait_edge_for`, `wait_notify_for`) is the only way out of a wait nobody notifies. The same
wait reached from a C++ task is cancellable — that column describes the C++ caller.

## C++ side

```cpp
namespace weave::sv {

class Edge {
 public:
  explicit Edge(const char* name);

  void fire();
  void wait();
  [[nodiscard]] bool wait(duration timeout);

  [[nodiscard]] bool bound() const noexcept;
};

int lookup_edge(const char* name) noexcept;
void claim_edge(const char* name, int ev_id) noexcept;

}  // namespace weave::sv
```

- **Constructor** registers `name`, creating the backend event if neither side has done so yet.
  It never suspends.
- **`fire()`** wakes every waiter currently registered under this name, in either language. It
  never suspends and does not latch: a waiter that arrives after the fire waits for the next one.
- **`wait()`** suspends the current task until `fire()` is called from SystemVerilog or C++. It has
  no timeout — use `wait(duration)` or wrap the whole body in `weave::timeout(body, d)`.
- **`wait(duration)`** is the bounded form: `true` when released by a fire, `false` when the timeout
  expired first. A non-positive timeout returns `false` immediately, because nothing is latched.
  It is usable without a task context (a testbench-side process), where the bound is the only way
  out; for an owning task, cancellation still throws `CancelledError`.
- **`bound()`** is `true` once a SystemVerilog `weave_edge` object exists for this name: always
  `false` under the SystemC backend (no testbench can claim it), and `false` under SVDPI until the
  testbench claims it. A payload that must work on both backends takes its cross-language branch on
  `bound()`.

`lookup_edge` and `claim_edge` are the DPI-callable helpers exported as `weave_sv_edge_id_` and
`weave_sv_edge_bind_`. `lookup_edge` returns the id registered for a name, or `-1` when neither side
has created it yet; `claim_edge` publishes the testbench's id and marks the name as claimed. They run
in simulation code that cannot handle an exception, so failures are swallowed — a lost claim only
leaves `bound()` false.

## SystemVerilog side

`import weave_pkg::*;` brings in everything below. The package is split into fragments under `sv/`,
one subject each; the names listed here are the whole testbench-facing contract.

### `weave_run`

```systemverilog
task automatic weave_run(output int status);
```

The one entry point a testbench calls. It bootstraps C++ — creating and spawning the root task that
runs the registered tests — then suspends this process until that root task is terminal and hands
back its landing status: `0` passed, `1` failed, `2` cancelled, the same three values
`weave::sc::run()` returns. The result line (`WEAVE TEST PASSED` / `WEAVE TEST FAILED (status=N)`) is
printed by the library itself when the root task lands, identically on both backends; the testbench
only checks `status`.

```systemverilog
initial begin
  automatic int status;
  weave_run(status);
  if (status != 0) $fatal(1);
end
```

It is the only wait on this side with nothing to bound it: it ends when the run does.

### Durations and `weave_now`

```systemverilog
function automatic longint weave_s(input longint n);
function automatic longint weave_ms(input longint n);
function automatic longint weave_us(input longint n);
function automatic longint weave_ns(input longint n);
function automatic longint weave_ps(input longint n);
function automatic longint weave_fs(input longint n);

function automatic longint weave_now();
```

An SV duration is the same quantity as a C++ `duration`: a signed int64 count of **femtoseconds**. A
unit constructor is the SV spelling of a literal — `10_ns` on the C++ side is `weave_ns(10)` here —
and it is the only unit-safe way to write one. A bare `time` value is not: it crosses a scope
boundary as an integer in the *caller's* timeunit with nothing converted, so a `10ns` literal
written in a 1 ns module arrives as `10`.

A count that would overflow int64 femtoseconds ends the run through `$fatal` instead of wrapping —
the verdict an out-of-range C++ literal gets at compile time. `weave_fs(n)` is the identity, for a
count already in femtoseconds.

`weave_now()` returns the current simulation time in that same unit, so
`weave_now() + weave_ns(10)` is a deadline and the difference of two instants is a duration. It
reads the backend tick, never the host's wall time, and needs no import.

### `weave_edge`

```systemverilog
class weave_edge;
  local string name_;
  local int    id_ = -1;

  function new(string n);          // adopt-or-publish, and mark the name as claimed
  function string name();          // the name the handle was constructed with
  function bit valid();            // false when registration failed
  function void fire();            // wake every waiter now
  task wait_edge();                // unbounded, needs the peer to fire
  task wait_edge_for(input longint timeout_fs, output bit hit);  // bounded
endclass
```

`new` asks C++ for the id it registered (`weave_sv_edge_id_`); only when C++ has not mentioned the
name yet does this side create the event and publish it (`weave_sv_edge_bind_`). `valid()` is
`id_ >= 0`; a handle whose registration failed is distinguishable from a live one. `wait_edge_for`
answers the same two ways as the C++ bounded form through `hit`, and for the same reason: a
testbench process has no task identity to cancel, so the bound is its only way out of a wait nobody
fires.

The bound is a **duration in femtoseconds** on both sides — `10_ns` here, `weave_ns(10)` there —
and each side converts it to ticks at the backend boundary. Never pass a bare `time` value: it
crosses into SystemVerilog as an integer in the caller's timeunit, with nothing converted.
`wait_edge_for` converts with `weave_sv_to_ticks_`; a sub-tick duration rounds up to one tick, so a
positive bound always waits, and a non-positive bound is a query answered without suspending.

### `weave_notify`

```systemverilog
class weave_notify;
  local int     id_ = -1;
  local longint count_ = 0;
  local int     waiters_ = 0;
  local bit     closed_ = 1'b0;

  function new();
  function bit is_closed();
  function longint generation();
  function void notify();
  task wait_notify();
  task wait_notify_for(input longint timeout_fs, output bit hit);
  function void close();
endclass
```

`weave_notify` is a SystemVerilog-only, per-object notification. Its wait semantics match a native
SystemVerilog `event` (`->e` / `@e`): **nothing is latched**, so a notification with no waiter is
lost and a waiter that starts after one never sees it. Relative to a native event it adds a bounded
wait (`wait_notify_for`), a notification counter (`generation()`), and `close()`, which destroys
its private event. It has no C++ handle and no name binding: only SystemVerilog code holding the
object can notify or wait on it. Each `weave_notify` owns a private id.

- **`new()`** creates the private event. Never suspends.
- **`notify()`** advances `generation()` and releases the waiters present right now. Nothing is
  latched, so a notification with no waiter is lost and a waiter that starts after one never sees
  it. Never suspends, and a no-op on a closed notification.
- **`wait_notify()`** suspends until the next notification or until the object is closed, whichever
  comes first, and returns immediately when it is already closed. Unbounded — use
  `wait_notify_for` when the wait must be able to end on its own.
- **`wait_notify_for(timeout_fs, hit)`** is the bounded form. `hit` is `1` when a `notify()`
  released the wait *or* when a `close()` did; `0` when the bound expired first, and `0` immediately
  for a non-positive bound (nothing is latched, so there is nothing to report and nothing to wait
  for).
- **`generation()`** is the notification count: a caller that was busy between two of its own waits
  compares a snapshot to find out whether it missed a notification. `hit` is decided by this count
  rather than by the wait status, because the status alone cannot tell a notification older than
  the wait apart from a fresh one (see [same-slot competition](event.md#same-slot-competition)).
- **`is_closed()`** reports the state `close()` set; a close releases the wait, so a `hit` that no
  notification explains is a close.
- **`close()`** is idempotent and never suspends: it releases the waiters it finds — they must wake
  up to observe the closed state — and destroys the id it owned, so a per-object event does not
  accumulate for the run's lifetime. An id must never vanish under a registered waiter, so when
  waiters exist the last one out returns the id in the same non-suspending step that retracts its
  registration.

Use `weave_notify` for a SystemVerilog-only notification owned by an object. It cannot be seen or
triggered from C++; use `weave_edge` (paired with C++ `sv::Edge`) whenever the notification crosses
the language boundary and both sides must agree on *which* event they mean.

## Binding and lifetime

The name is the binding: one name is one backend event for the whole run, whichever side creates it
first. C++ registers the id in the constructor; SystemVerilog asks for it by name and publishes its
own when C++ was not there yet.

Nothing is destroyed. The lifetime is the run's, so the "no waiter may outlive its event" discipline
of a raw handle does not apply here, and `bound()` is the only probe: never destroy a name-table
entry.

An `Edge` is a handle, not the event. The per-name entry lives in the table for the whole run, and
an `Edge` holds one pointer to it (8 bytes, trivially copyable, no allocation of its own). Copies are
free, and exactly like the backend id they share, two `Edge`s built from one name refer to the same
event — copying an `Edge` into a task body is the natural gesture. This is not the `Event::Impl`
pattern,
where every object gets a private impl: here the impl is per **name**, because sharing the backend
event is the documented semantics.

## Timing contract

A fire and a wait that must pair are ordered by an event or by another `sv::Edge` / `weave_edge` —
never by a `#delay` assumption. The classic trap: the C++ side fires before the testbench even
constructs its `weave_edge`. The fire is then lost (nothing is latched), and the testbench waits
forever. The testbench must construct its `weave_edge` before the C++ side fires; a testbench
process that creates its `weave_edge` later must wait until the C++ side is parked in `wait()`,
ordered by an event or another `sv::Edge` / `weave_edge`.

There is no `wait` without a bound for a testbench process, and no task identity to cancel it — so
every SV-side wait that can be abandoned uses a bounded form: `wait_edge_for` on `weave_edge`,
`wait_notify_for` on `weave_notify`.

## Example: C++ fires, SystemVerilog waits

```cpp
// C++ side
using namespace weave::literals;

void producer_side() {
  weave::sv::Edge ready{"ready"};
  weave::sv::Edge ack{"ack"};

  weave::Task producer = weave::create_task("producer", [&] {
    // ... produce ...
    ready.fire();       // lost if the testbench is not waiting yet
    ack.wait(10_ns);    // wait for the testbench's acknowledgement
  });
  (void)producer;
}
```

```systemverilog
// SystemVerilog side: construct the weave_edge before C++ runs anything that fires it
weave_edge ready = new("ready");
weave_edge ack   = new("ack");

ready.wait_edge();          // released by the C++ fire
ack.fire();                 // acknowledge
```

`ack` is a `weave_edge`, and it is what makes the handshake order-independent: neither side can
pass its blocking point before the other has parked.

## Example: the cross-language branch

```cpp
#include <stdexcept>

#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(edge_demo) {
  sv::Edge edge{"edge_demo"};
  if (edge.bound()) {
    // an SVDPI testbench claimed the name: a real cross-language handshake is possible
    edge.fire();
  } else {
    // SystemC backend (or no testbench): exercise the local sv::Edge only
    Task waiter = create_task("waiter", [&] { edge.wait(); });
    edge.fire();
    waiter.await();
  }
}
```

A payload that asserts a cross-language handshake unconditionally passes on SVDPI with a testbench
and fails on SystemC, where `bound()` is always `false`.

## Failures

| Operation | Condition | Result |
|---|---|---|
| `Edge(name)` | any name | registers the name; never fails |
| `wait()` | cancelled while waiting (C++ task) | `CancelledError` |
| `wait(timeout)` | bound expired | `false`; nothing latched |
| `wait(timeout)` | non-positive timeout | `false` without suspending |
| `lookup_edge` / `claim_edge` | any failure | swallowed; `-1` / no-op |
| `weave_edge::new` | registration failed | `valid()` is `false` |
| `weave_edge::wait_edge_for` | bound expired | `hit` is `0`; nothing latched |
| `weave_notify::notify`, `close` | notification already closed | no-op, no failure |
| `weave_notify::wait_notify_for` | closed before the call | returns with `hit` `0` |
| `weave_notify::wait_notify_for` | notify or close during the wait | `hit` is `1` |
| `weave_notify::wait_notify_for` | bound expired / non-positive bound | `hit` is `0` |
| `weave_s/ms/us/ns/ps/fs(n)` | count out of int64 femtoseconds | `$fatal` ends the run |

No SV-side wait throws: there is no exception mechanism across the boundary and no task identity
to cancel, so every failure on this side is a returned flag, a swallowed no-op, or the run's end.

## Related

- [Event](event.md) — the `Event` and `Pulse` primitives on the C++ side; `weave_notify` is
  SystemVerilog-only and has no binding to them.
- [Time](time.md) — the femtosecond durations both sides use.
- [Backends](../backends.md) — the DPI symbol table and the suspension model behind these names.
- [Architecture: out-of-weave blocking](../architecture.md#out-of-weave-blocking-and-ownerless-waits).
