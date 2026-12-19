# API reference

Every public symbol in weave is declared in `include/weave/`, one header per domain, and the
umbrella header `<weave/weave.hpp>` includes them all. The SystemVerilog half of the surface is the
package `sv/weave/weave_pkg.sv`; both halves are documented on the same page. This reference documents the
contract of each symbol: what it does, whether it suspends, whether it can be cancelled, what it
throws, where it may be called from, and the example that pins the intended use.

## How to read a page

The API is ordinary blocking C++: no coroutine, no `await`, no future. A call either returns in the
same simulation instant or suspends the caller's whole process. The tables use these columns:

| Column | Meaning |
|---|---|
| **Suspends** | `no` — returns without giving control to another task; `queued` — suspends only when the operation cannot complete immediately; `yes` — suspends whenever the stated condition is not already satisfied; `bounded` — the suspension is also bounded by a timeout. |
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
| `<weave/debug.hpp>` | `debug::snapshot`, `debug::dump`, `weave::fatal` | [Diagnostics](debug.md) |
| `<weave/sv.hpp>` | `sv::Edge` | [SystemVerilog](sv.md) |
| `sv/weave/weave_pkg.sv` | `weave_edge`, `weave_notify`, `weave_s` … `weave_fs`, `weave_now` | [SystemVerilog](sv.md) |
| `sv/weave/weave_pkg.sv` | `weave_run` | [Test bootstrap](test.md#weave_run) |
| `<weave/test.hpp>` | `WEAVE_TEST`, `register_test` | [Test bootstrap](test.md) |
| `<weave/sc.hpp>` | `weave::sc::run` | [Test bootstrap](test.md#weavescrun) |

The header layering is `time → task/event → sync → test`; a header includes only what sits below it.
Including `<weave/weave.hpp>` is always valid and is the recommended default.

Wait kinds (leaf, synchronization composite, task-lifecycle composite), task context, the single
in-weave blocking point and in-weave versus out-of-weave blocking are defined in
[Concepts: suspension happens only at blocking points](../concepts.md#suspension-happens-only-at-blocking-points).
Every suspending call indexed below follows those definitions; the SystemVerilog-side waits are
out-of-weave blocking and are covered on the [SystemVerilog](sv.md) page.

## Failures

Failures have three grades. A page's **Failures** table lists only the entries that its own members
can produce.

| Grade | Type | Typical cause |
|---|---|---|
| Recoverable misuse | `std::logic_error` | `Lock::release` while unlocked, `BoundedSemaphore` over-release, an invalid `Task` handle, combinator misuse. Thrown before any state is mutated. |
| Operational failure | `CancelledError`, `TimeoutError`, `BrokenBarrierError`, `QueueEmpty`, `QueueFull`, `QueueShutDown`, `ExceptionGroup`, `std::overflow_error`, `std::domain_error` | A cancellation landed, a deadline expired, a barrier was broken, a queue could not serve the call, or arithmetic left the representable range. These are normal paths and derive from `std::exception` except `CancelledError`. |
| Contract violation | none — the run ends | A task-lifecycle composite wait without a task context, `Task::await()` on itself, `TaskGroup::wait()` from one of its own children, `shield()` on the running task, or `weave::fatal(why)`. The core prints the diagnosis, dumps the wait graph, and terminates through the backend's failure channel. |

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
  host wall time.
- **State is published before a suspension.** Once a call suspends, another task may run and inspect
  everything the caller has written. Leave shared state consistent before the call.
- **C++17 is the floor.** No public header requires a C++20 feature.

The model behind these rules — task, blocking point, cancellation, terminal state — is on
[Concepts](../concepts.md); the asyncio correspondence is the [mapping table](../asyncio.md).
