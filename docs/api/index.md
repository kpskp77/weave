# API reference

Every public symbol in weave is declared in `include/weave/`, one header per domain, and the
umbrella header `<weave/weave.hpp>` includes them all. The SystemVerilog half of the surface is the
package `sv/weave_pkg.sv`; both halves are documented on the same page. This reference documents the
contract of each symbol: what it does, whether it suspends, whether it can be cancelled, what it
throws, where it may be called from, and the example that pins the intended use.

## How to read a page

The API is ordinary blocking C++: no coroutine, no `await`, no future. A call either returns in the
same simulation instant or suspends the caller's whole process. The tables use these columns:

| Column | Meaning |
|---|---|
| **Suspends** | `no` — returns without giving control to another task; `queued` — suspends only when the operation cannot complete immediately; `yes` — suspends whenever the stated condition is not already satisfied; `bounded` — the suspension also has a deadline leg. |
| **Cancellable** | Whether a `CancelledError` can be injected at that call for a task that is cancelled while it waits. An ownerless wait (below) has no task to cancel, so it can never be cancelled. |
| **Throws** | Exceptions other than the omnipresent `CancelledError`. Exact conditions are listed under each page's **Failures** section. |

A table shows the name and its contract; the full signature, including default arguments, is in the
section below the table.

## Headers and pages

| Header | Public symbols | Reference |
|---|---|---|
| `<weave/time.hpp>` | `duration`, `time_point`, `now`, `literals` | [Time](time.md) |
| `<weave/task.hpp>` | `Task`, `create_task`, `current_task`, `sleep`, `wait_until`, `CancelledError` | [Tasks](task.md) |
| `<weave/event.hpp>` | `Event`, `Pulse` | [Event](event.md) |
| `<weave/locks.hpp>` | `Lock`, `LockGuard`, `Condition` | [Lock](locks.md) |
| `<weave/queue.hpp>` | `Queue<T>`, `LifoQueue<T>`, `PriorityQueue<T>`, `QueueEmpty`, `QueueFull`, `QueueShutDown` | [Queue](queue.md) |
| `<weave/semaphore.hpp>` | `Semaphore`, `SemaphoreGuard`, `BoundedSemaphore`, `BoundedSemaphoreGuard` | [Semaphore](semaphore.md) |
| `<weave/barrier.hpp>` | `Barrier`, `BrokenBarrierError` | [Barrier](barrier.md) |
| `<weave/sync.hpp>` | `gather`, `wait_for`, `timeout`, `wait`, `shield`, `as_completed`, `TaskGroup`, `TimeoutError`, `ExceptionGroup` | [Combinators](sync.md) |
| `<weave/debug.hpp>` | `debug::snapshot`, `debug::take_unretrieved_failures`, `debug::dump`, `weave::fatal` | [Diagnostics](debug.md) |
| `<weave/sv.hpp>` | `sv::Edge`, `lookup_edge`, `claim_edge` | [SystemVerilog](sv.md) |
| `sv/weave_pkg.sv` | `weave_run`, `weave_edge`, `weave_pulse`, `weave_s` … `weave_fs`, `weave_now` | [SystemVerilog](sv.md) |
| `<weave/test.hpp>` | `WEAVE_TEST`, `register_test` | [Tests](test.md) |
| `<weave/sc.hpp>` | `weave::sc::run` | [Tests](test.md#weavescrun) |

The header layering is `time → task/event → sync → test`; a header includes only what sits below it.
Including `<weave/weave.hpp>` is always valid and is the recommended default.

## Blocking points and task context

A **task context** is a process that runs a weave task body. `current_task()` reports it; the
harness chain (done callbacks, backend bootstrap code) and testbench processes have none. Two classes
of suspending calls exist:

| Class | Members | Outside a task context |
|---|---|---|
| Event-based suspending calls | `sleep`, `wait_until`, `Event::wait`, `Pulse::wait`, `sv::Edge::wait`, `Lock::acquire`, `Condition::wait`, `Semaphore::acquire`, `Barrier::wait`, `Queue::put`/`get`/`join`, `gather` | Allowed, as an **ownerless wait**: with no `TaskRecord` the process suspends at the shared blocking point, the wait is listed by `debug::snapshot().ownerless_waiters`, no cancellation can be delivered (there is no task to cancel), and only the overloads that take a duration can bound it. Called from inside a task, every one of them owns the wait and *is* cancellable there. |
| Task-lifecycle calls | `Task::await`, `wait_for`, `timeout`, `wait`, `as_completed::next`, `TaskGroup::wait` | **Fatal.** They need a task to own the wait; the core prints `weave: fatal: ...` and ends the run. |

Every weave suspension ends at the same `backend_wait` → `port::wait` blocking point. A **leaf wait**
suspends on one intrinsic event, timeout and cancellation wait and holds no task-lifecycle state —
`sleep`, `wait_until`, `Event::wait`, `Pulse::wait`, `sv::Edge::wait`. A **composite wait** builds
its wake-up condition from protocol state or another task's lifecycle; synchronization composites
such as `Lock::acquire` and `gather` park through leaf waits, while task-lifecycle composites wait
on completion and may cancel or land a task. Both definitions are in
[concepts](../concepts.md#wait-kinds-and-where-a-suspension-sits). The table above splits by what a
call needs from the caller's identity — nothing, or a `TaskRecord` — not by leaf versus composite.
In-weave versus out-of-weave blocking is a separate axis.

A SystemVerilog-side wait (`weave_run`, `wait_edge`, `wait_edge_for`, `wait_pulse`, `wait_pulse_for`)
belongs to none of the rows above: it suspends a testbench process, which never carries a task
identity, so it is never cancellable and its only way out is the consumer finishing or a bound. The
[SystemVerilog](sv.md) page covers them.

`create_task`, `Task::cancel`, the queries, `Event::set`/`clear`, `Pulse::fire`, `Lock::release`,
`Semaphore::release`, `Barrier::abort`/`reset`, `Queue::shutdown`, `debug::snapshot` and
`debug::dump` never suspend and are callable from any process context that runs simulation code.

A suspension reached under simulator frames — a C++ blocking call made from an `import "DPI-C"` — is
still owned and cancellable for a task, but the resulting `CancelledError` must be caught before the
import returns: no exception may leave an import. The architecture page explains the backend reason.

## Failures

Failures have three grades. A page's **Failures** table lists only the entries that its own members
can produce.

| Grade | Type | Typical cause |
|---|---|---|
| Recoverable misuse | `std::logic_error` | `Lock::release` while unlocked, `BoundedSemaphore` over-release, an invalid `Task` handle, combinator misuse. Thrown before any state is mutated. |
| Operational failure | `CancelledError`, `TimeoutError`, `BrokenBarrierError`, `QueueEmpty`, `QueueFull`, `QueueShutDown`, `ExceptionGroup`, `std::overflow_error`, `std::domain_error` | A cancellation landed, a deadline expired, a barrier was broken, a queue could not serve the call, or arithmetic left the representable range. These are normal paths and derive from `std::exception` except `CancelledError`. |
| Contract violation | none — the run ends | A task-lifecycle call without a task context, `Task::await()` on itself, `TaskGroup::wait()` from one of its own children, `shield()` on the running task, or `weave::fatal(why)`. The core prints the diagnosis, dumps the wait graph, and terminates through the backend's failure channel. |

`CancelledError` deliberately does **not** derive from `std::exception`; catch it by type or write
`catch (...)`. `TimeoutError`, `BrokenBarrierError`, `QueueEmpty`, `QueueFull`, `QueueShutDown` and
`ExceptionGroup` do derive from `std::exception` and may be handled by a generic backstop.

## Contracts shared by every page

- **Handles share.** `Event`, `Pulse`, `Lock`, `Condition`, `Semaphore`, `BoundedSemaphore`,
  `Barrier`, `Queue<T>` and their flavours are value handles over a shared object. Copying one
  copies the reference; passing it by value into a task body gives both sides the same object.
  `Task` is a handle too, but copying it copies only the identity.
- **No thread safety.** The model has one active simulation process per instant; primitives need
  no internal mutex and are not meant to be touched from OS threads.
- **Simulation time only.** Deadlines, timeouts and `debug::snapshot` ages are simulation time, never
  wall clock.
- **State is published before a suspension.** Once a call suspends, another task may run and inspect
  everything the caller has written. Leave shared state consistent before the call.
- **C++17 is the floor.** No public header requires a C++20 feature.

The model behind these rules — task, blocking point, cancellation, terminal state — is on
[Concepts](../concepts.md); the asyncio correspondence is the [mapping table](../asyncio.md).
