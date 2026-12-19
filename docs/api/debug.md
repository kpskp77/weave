# Debug

**Header:** `<weave/debug.hpp>`

This page covers where weave's diagnostics go — the optional core trace and the `SIMLOG_LEVEL`
switch — the read-only view of the task wait graph, the warnings for exceptions that were never
retrieved, and `weave::fatal`, the one entry that forcibly terminates the run. Nothing in this page
is a synchronisation primitive: no call suspends, and nothing in `weave::debug` changes library
state, so it is safe to call from a failing test, a done callback, or the harness chain (where no
task context exists).

## At a glance

| Symbol | Suspends | Throws | Ends the run |
|---|---|---|---|
| `debug::snapshot()` | no | `std::bad_alloc` only | no |
| `debug::dump(tag)` | no | never (`noexcept`) | no |
| `weave::fatal(why)` | no | never (`noexcept`, `[[noreturn]]`) | yes |

## Trace

Every diagnostic and the optional core trace go through [`simlog`](https://github.com/kpskp77/simlog). Each module has its own logger,
and every logger name sits under the `weave.` prefix:

| Logger | Covers |
|---|---|
| `weave.task` | task lifecycle: spawn, run, suspension and resume, cancellation, terminal state |
| `weave.event` | `Event`/`Pulse` trigger and waiter queueing |
| `weave.locks` | `Lock` hand-off and `Condition` notification |
| `weave.semaphore` | permit return and hand-off |
| `weave.barrier` | barrier trip, abort and reset |
| `weave.sync` | `gather`, `wait_for`, `timeout` and `TaskGroup` failure/cancellation paths |
| `weave.registry` | test start, unretrieved-failure warnings and the run headline |
| `weave.debug` | `debug::dump()` snapshots and `fatal()` reports |

The optional trace uses two levels, both below the default `info` level, so neither produces
output until `SIMLOG_LEVEL` raises a module:

- `debug` — lifecycle and failure-diagnosis events to inspect when a run hangs or fails (spawn,
  terminal state, cancellation, `gather`'s first failure, `wait_for` timeout, `TaskGroup` cascade,
  barrier abort/reset, test start).
- `trace` — the hot bookkeeping paths (every suspension/resume, event edges, lock/semaphore
  hand-offs, barrier trips), with full detail and more output.

`SIMLOG_LEVEL` is read once per process, on creation of the first logger. A bare level name sets the
global level (`trace`, `debug`, `info`, `warn`, `err`, `critical` or `off`); comma-separated
`module=level` rules override individual modules. `*` matches any sequence of characters, and the
most specific matching rule wins — an exact name first, then more literal characters, then the rule
written later:

```bash
SIMLOG_LEVEL="weave*=debug"       # every core module at debug
SIMLOG_LEVEL="weave.task=trace"   # only the task lifecycle, with full suspension detail
SIMLOG_LEVEL="weave.event=off"    # silence one module
```

## `snapshot()`

```cpp
namespace weave::debug {

struct Waiter {
  int task_id = -1;
  std::string task_name;
  int ev_id = -1;        // -1 when the wait has no wake-up event and is timeout-only
  duration blocked_for;  // simulation time spent blocked
};

struct OwnerlessWaiter {
  std::string primitive;  // leaf wait label: "Event::wait", "sleep", ...
  int ev_id = -1;         // -1 for a timeout-only wait
  duration blocked_for;
};

struct Snapshot {
  std::vector<Waiter> waiters;                    // task-id order
  std::vector<std::string> pending_tasks;         // created, not yet terminal
  std::vector<OwnerlessWaiter> ownerless_waiters; // registration order
};

Snapshot snapshot();

}  // namespace weave::debug
```

`snapshot()` is a pure export: no suspension, no state change.

- `waiters` lists every task blocked right now, in task-id order, with the backend event id it is
  blocked on and how long it has been blocked in simulation time. `ev_id == -1` means the wait has
  no wake-up event and ends only when its timeout expires (a `sleep`, a `wait_for` deadline).
- `pending_tasks` lists every task that was created but has not reached a terminal state, blocked
  or not. A task that has been scheduled but has not run yet appears here too. Names, not handles: a
  snapshot is diagnostic data to inspect, not a control surface.
- `ownerless_waiters` lists non-task processes blocked in an ownerless wait, in registration
  order. A wait is ownerless only when called with no task context; leaf waits
  (`sleep`/`wait_until`, `Event::wait`, `Pulse::wait`, `sv::Edge::wait`) and synchronization
  composite waits (`gather`, `Lock`, `Semaphore`, `Barrier`, `Queue`, `Condition`) are the calls
  that permit it. Called from a task, the same primitives produce ordinary owned waits. Ownerless
  waits have no task id and nothing can cancel them, so they stay out of the other two lists.
  `primitive` names the leaf wait that actually parked: `Lock::acquire` and `gather`, for example,
  both report `Event::wait`.

What a snapshot can and cannot tell you: the core knows which event each task is blocked on and for
how long, because every in-weave wait passes through the single blocking point. It does **not** know
who is supposed to wake that event — `Event` and `Pulse` are value objects and any party may
`set()`/`fire()` — so a snapshot shows who is blocked right now and on what, not who is responsible
for waking it. It cannot prove that the blocked tasks form a cycle, or that no further progress is
possible. Out-of-weave blocking (a call the core does not drive) is invisible to both lists by
construction.

## `dump()`

```cpp
void dump(const char* tag = "weave") noexcept;
```

`dump()` is the logging counterpart of `snapshot()`: it takes a `Snapshot` at call time and writes
its three lists through `simlog` (`"weave.debug"`, info) — the same stream and simulation-time
stamp as the rest of the core trace, so `SIMLOG_LEVEL` controls it like any other module. `tag`
becomes the `[tag]` prefix on every line; a null or empty `tag` falls back to `"weave"`.

## `fatal()`

```cpp
[[noreturn]] void fatal(std::string_view why) noexcept;
```

Ends the run on the caller's verdict that the simulation cannot continue. It writes
`weave: fatal: <why> (task N '<name>')` through `simlog` at critical, calls
`debug::dump("fatal")` to log the wait graph, flushes the sinks and terminates through the
backend's own failure channel (`$fatal` / `SC_REPORT_FATAL`). The diagnosis reaches the
simulator's transcript and no C++ frame unwinds into the kernel.

The core ends the run through the same path when it detects a contract violation it can prove
is unrecoverable: `Task::await()` on the executing task itself, `TaskGroup::wait()` called from
one of the group's own children, `shield()` on the running task, a task-lifecycle composite wait
(`Task::await`, `wait_for`, `timeout`, `wait`, `as_completed::next`, `TaskGroup::wait`) with no
task context — a done callback or a testbench process, where leaf waits and synchronization
composite waits are still ordinary ownerless waits — and, defensively, a blocking point reached
after the task body returned. At those sites the headline carries a `site <file:line>` clause,
and `debug::dump("fatal")` runs before termination as well.

`fatal()` does not throw. If it threw, the caller — or a combinator above it — could catch the
exception; the task could then finish normally, no task would reach FAILED, and the run would still
print its pass marker even though the caller had declared the simulation cannot continue. A verdict
that can be caught can be swallowed. So `fatal()` ends the run directly through the backend's
failure channel instead of unwinding. It is usable from any process context — a task body, a done
callback, an ownerless testbench export — since it needs no task; the report names the executing
task when there is one. The backend's failure channel needs the simulation kernel, so call
it only from simulation code, never from static initialisation, a thread of your own, or after the
run has stopped. `why` is one line; the report is truncated if it does not fit the fixed 1 KiB
buffer.

## Unretrieved failure warnings

After every test, the registered-test driver sweeps FAILED tasks whose exception has never been
retrieved — not awaited, not gathered, not collected by a combinator — and logs one warning per
task through `simlog` (`"weave.registry"`, warning), between that test's `[PASS]`/`[FAIL]` line
and the next test's:

```text
[           0 ps][weave.registry][warning] task 7 'worker': exception was never retrieved: boom
```

This is the analogue of asyncio's "Task exception was never retrieved". A failure is **retrieved**
when someone observes it through the API: an `await()` rethrows it (so do `wait_for` and `timeout`,
which rethrow through `await()`), and the combinators that hand failures to the caller —
`gather()`, `gather(..., return_exceptions)`, and `TaskGroup::wait()` — collect it, including a
sibling's late failure after `gather()` has already returned on the first one. Merely knowing that
a task landed does not retrieve it: waiting for completion without reading the outcome, inspecting
a snapshot, or destroying the handle leaves the failure unretrieved. There is no API to report a
failure or mark it handled; the sweep runs automatically and warns at most once per task. Reporting
is **warning-only**: it does not fail the run, and it does not consume the exception — a later
`await()` still rethrows it.

The sweep is pure bookkeeping: it does not suspend, needs no task context, and touches no
simulation state. It has no public entry point; the registered-test driver performs it
automatically.

## Example: reading the wait graph

```cpp
#include <stdexcept>
#include <string>
#include <vector>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(debug_demo) {
  Task sleeper = create_task("sleeper", [] { sleep(100_ns); });

  sleep(1_ns);  // let the sleeper park first

  const debug::Snapshot snap = debug::snapshot();
  bool found = false;
  for (const debug::Waiter& w : snap.waiters) {
    if (w.task_name == "sleeper") {
      found = true;
      if (w.ev_id != -1) throw std::logic_error("debug_demo: sleep should be timer-only");
      if (w.blocked_for <= 0_fs) throw std::logic_error("debug_demo: wrong blocked_for");
    }
  }
  if (!found) throw std::logic_error("debug_demo: sleeper missing from the wait graph");

  debug::dump("debug_demo");  // logs the snapshot through simlog, at info level
  sleeper.await();
}
```

## Example: an unretrieved failure warning

```cpp
WEAVE_TEST(debug_unretrieved_demo) {
  Task failing = create_task("failing", [] { throw std::runtime_error("boom"); });

  (void)wait({failing});  // landing is observed, the exception is not retrieved
  // After this test returns, the driver logs:
  // task N 'failing': exception was never retrieved: boom
}
```

`failing` stays FAILED; the warning is not an error and the run still passes.

## Example: a run that must stop

```cpp
// Only in a run that cannot continue. The report names the executing task and the
// wait graph; the process terminates through the backend's failure channel.
if (!retry_converged) {
  weave::fatal("retry loop did not converge");
}
```

## Related

- [Concepts: a simulation process is a coroutine](../concepts.md#a-task-is-a-simulation-process).
- [Architecture: deadlocks](../architecture.md#deadlock-diagnostics-only-the-edges-the-core-can-see).
- [Task](task.md) — the lifecycle the snapshot reports.
- [Test bootstrap](test.md) — the driver that performs the unretrieved-failure sweep.
- [Architecture: why contract violations are fatal](../architecture.md#why-contract-violations-are-fatal) — the contract of `weave::fatal`.
