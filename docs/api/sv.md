# SystemVerilog edges

**Headers:** `<weave/sv.hpp>`, `sv/weave_edge.svh`

`sv::Edge` is a named edge shared between C++ and SystemVerilog: one edge both languages fire and
wait on, bound by name. It is the stable-id counterpart of `Event`. `Event` allocates a fresh wake
event per waiter (which is what makes it safe for many waiters), so it has no stable id to hand to a
testbench; an edge's id is the name, fixed for the whole run.

The semantics are the port's edge semantics: **nothing is latched**. A `fire()` that happens before
the peer waits is lost, exactly like `->e` on a SystemVerilog event. This is a deliberate difference
from `Event`, which latches.

## At a glance

| C++ | SystemVerilog | Suspends | Cancellable |
|---|---|---|---|
| `sv::Edge e{"clk"}` | `weave_edge e = new("clk")` | no | — |
| `e.fire()` | `e.fire()` | no | — |
| `e.wait()` | `e.wait_edge()` | yes | yes (C++ task) |
| `e.wait(10_ns) -> bool` | `e.wait_edge_for(weave_ns(10), hit)` | yes, bounded | yes (C++ task) |
| `e.bound()` | `e.valid()`, `e.name()` | no | — |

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

- **Construction** registers `name`, creating the backend event if neither side has done so yet.
  It never suspends.
- **`fire()`** wakes every waiter registered on this edge right now, in either language. It never
  suspends and does not latch: a waiter that arrives after the fire waits for the next one.
- **`wait()`** suspends the current task until the edge is fired by the other language or by
  `fire()`. It has no timeout leg — use `wait(duration)` or wrap the whole body in
  `weave::timeout(body, d)`.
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

## Binding and lifetime

The name is the binding: one name is one backend event for the whole run, whichever side creates it
first. C++ registers the id in the constructor; SystemVerilog asks for it by name and publishes its
own when C++ was not there yet.

Nothing is destroyed. The lifetime is the run's, so the "no waiter may outlive its event" discipline
of a raw handle does not apply here, and `bound()` is the only probe: never destroy a name-table
entry.

An `Edge` is a handle, not the event. The per-name entry lives in the table for the whole run, and
an `Edge` holds one pointer to it (8 bytes, trivially copyable, no allocation of its own). Copies are
free, and exactly like the backend id they share, two `Edge`s built from one name stay one edge —
copying an `Edge` into a task body is the natural gesture. This is not the `Event::Impl` pattern,
where every object gets a private impl: here the impl is per **name**, because sharing the backend
event is the documented semantics.

## Timing contract

A fire and a wait that must pair are ordered by an event or by another edge — never by a `#delay`
assumption. The classic trap: the C++ side fires before the testbench even constructs its
`weave_edge`. The fire is then lost (nothing is latched), and the testbench waits forever. The
testbench must construct its edge before the C++ side fires; a leg that creates its edge later must
wait until the C++ side is parked in `wait()`, ordered by an event or another edge.

There is no `wait` without a bound for a testbench process, and no task identity to cancel it — so
every SV-side wait that can be abandoned uses `wait_edge_for`.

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
// SystemVerilog side: construct the edge before C++ runs anything that fires it
weave_edge ready = new("ready");
weave_edge ack   = new("ack");

ready.wait_edge();          // released by the C++ fire
ack.fire();                 // acknowledge
```

The `ack` edge is what makes the handshake order-independent: neither side can pass its blocking
point before the other has parked.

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
    // SystemC backend (or no testbench): exercise the local edge only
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

## Related

- [Event](event.md) — the latched, per-waiter counterpart for C++-only code.
- [Time](time.md) — the femtosecond durations both sides use.
- [Architecture: suspension outside weave](../architecture.md#suspension-outside-weave-foreign-blocking-and-ownerless-waits).
