# Concepts

## A task is a simulation process

A **task** is a C++ function running in its own simulation process — an SV process under the SVDPI
backend, an SC_THREAD under the SystemC backend. Tasks are cooperative: exactly one runs at any CPU
instant, and it runs uninterrupted until it reaches a **blocking point** (see below). Nothing
preempts it, and no other task can observe its local state mid-execution.

Consequences you can rely on:

- Code between two blocking points is **atomic** with respect to other tasks. Shared state needs no
  mutex, no `std::atomic`, no lock-free tricks — ordinary reads and writes suffice.
- There is no data race to defend against, only **ordering** to arrange: use an `Event`, a `Queue`,
  or another primitive to sequence work, never a guessed delay.

## Suspension happens only at blocking points

A **blocking point** is a call that suspends the current task: `sleep`, `wait_until`, `Event::wait`,
`Pulse::wait`, `sv::Edge::wait`, `Task::await`, the blocking forms of the combinators
(`gather`/`wait_for`/`timeout`/`wait`/`as_completed::next`/`TaskGroup::wait`), and the queueing
paths of `Lock`/`Condition`/`Semaphore`/`Barrier`/`Queue`. At a blocking point the whole C++
call stack freezes and the simulator schedules another process.

Two rules follow:

- **Non-blocking calls never yield.** `Event::set`, `Queue::put_nowait`, `Lock::release`, queries
  like `done()` or `qsize()` — all return in the same simulation instant, and control stays with
  your task.
- **State must be consistent before you suspend.** Once your task blocks, other tasks run and can
  read or modify anything your task published. Leave shared state in a valid shape *before* the
  call that may suspend.

`sleep(0_fs)` — `sleep` with a zero duration — is the explicit yield: it suspends for zero simulation
time, letting other ready tasks run, and is the fair way to write a polling loop.

### Wait kinds and where a suspension sits

Six terms are used precisely:

- **Leaf wait**: a suspending call whose suspension is one intrinsic wait, with a wake-up condition
  limited to that event, its optional timeout and cancellation. It owns no task lifecycle: it has
  no target `Task`, does not wait for another task to finish or land, does not read or change a
  task's terminal state, result or exception, registers no done callback, and cancels no task. A
  leaf wait called inside a task still has the caller's own `WAITING` state and wait node recorded
  by the shared blocking primitive; that bookkeeping belongs to the suspension, not to the leaf
  call. Members: `sleep`, `wait_until`, `Event::wait`, `Pulse::wait`, `sv::Edge::wait`.
- **Composite wait**: a suspending call whose wake-up condition is built from protocol state or
  another task's lifecycle rather than one intrinsic wait. It holds that higher-level state and
  may perform transitions, cancellation or completion dispatch after waking. It has two subclasses:
  - **Synchronization composite wait**: holds primitive-protocol state and parks through a leaf
    wait such as `Event::wait`: `Lock::acquire`, `Condition::wait`, `Semaphore::acquire`,
    `Barrier::wait`, `Queue::put`/`get`/`join`, `gather`.
  - **Task-lifecycle composite wait**: holds task-completion state and may cancel a task or wait
    for it to land: `Task::await`, `wait_for`, `timeout`, `wait`, `as_completed::next`,
    `TaskGroup::wait`.
- **Task context**: the calling simulation process is executing a task body, so `current_task()` has
  a value. The identity belongs to the simulation process and stays set across a nested
  export/import call made by that body; testbench processes, `sc_main`, non-task `SC_THREAD`s, done
  callbacks and the harness have no task context.
- **In-weave blocking**: the process suspends at weave's single blocking point (`backend_wait` →
  `port::wait`). Weave owns the suspension and records it: as a task wait node when there is a task
  context, or in `ownerless_waiters` when there is none. A suspension can end in at most three ways:
  a wake-up event, an optional timeout, or cancellation — and cancellation is available only with a
  task context.
- **Out-of-weave blocking**: the process suspends without reaching `backend_wait` — a consumer's
  SV wait, a `#delay` inside an import, a blocking third-party call. Weave sees no wait
  (`state` stays `RUNNING`, no wait node) and cannot deliver a cancellation there.
- **Ownerless wait**: an in-weave wait initiated by a process with no task context. With no
  `TaskRecord` and no cancellable `Task` handle, it borrows weave's blocking channel and its
  optional timeout capability: it can be ended by an event or a timeout, never by cancellation, and
  is recorded in `ownerless_waiters` for diagnostics. It is an instance of a wait, not a class of
  call: every leaf wait and every synchronization composite wait may run ownerless, while a
  task-lifecycle composite wait is fatal there. If no timeout overload is used, only a trigger can wake
  it.

Call families and their task-context requirement:

| Family | Structure | Without a task context |
|---|---|---|
| Leaf waits | one intrinsic wait, no protocol state | ownerless wait allowed |
| Synchronization composite waits | protocol state, parks through a leaf wait | ownerless wait allowed |
| Task-lifecycle composite waits | task-completion state, may cancel or land a task | **Fatal** |

Leaf versus composite is a semantic layer, independent of task context and of in-weave versus
out-of-weave blocking: both kinds suspend at the same blocking point when the wait stays inside
weave. Ownerless eligibility is not the same axis: it depends on whether the wait can run without a
task context (see the table above), and a composite wait can fall on either side.

Task context and in-weave versus out-of-weave blocking are independent axes:

| | task context | no task context |
|---|---|---|
| in-weave blocking | owned wait: wait-graph node, cancellable, cancellation lands at once | **ownerless wait**: `ownerless_waiters`, no cancellation, nothing to cancel |
| out-of-weave blocking | task body stays `RUNNING`, no wait node; `cancel()` arms a flag that lands after it returns | not a weave wait at all; invisible and uncancellable (e.g. a testbench SV wait) |

Only in-weave blocking is a blocking point; out-of-weave blocking of a task body is the
exception to the "time does not advance" rule below.

## Time is simulation time

All times are **simulation time**, stored as int64 femtoseconds (≈ 2.56 h ceiling). Literals build
durations: `100_ns`, `1_us`, `500_ps`. The backend tick (1 ps on both shipped backends) is the
resolution: `now()` does not advance between two blocking points of one task, because the body runs
in zero simulation time. The exception is a task body blocked out of weave (see
[architecture](architecture.md#blocking-outside-the-task-wait-graph-and-under-simulator-frames)): simulation time advances while
nobody is waiting on it.

- `now()` — return the current simulation time; callable from anywhere, never suspends, never decreases.
- `wait_until(deadline)` — suspend until an absolute `time_point`; an expired deadline returns
  immediately, without even a yield.
- Arithmetic on durations throws on overflow instead of wrapping (`std::overflow_error`,
  `std::domain_error` for division by zero). An out-of-range literal is a compile error.

## Tasks have a lifecycle

`create_task(name, body)` **schedules** a task; the body does not run until the current task reaches
its next blocking point — the same timing as asyncio's `create_task`. A task moves through
`PENDING → RUNNING → (WAITING ⇄ RUNNING) → terminal state`:

| Terminal state | Reached when | Observed by |
|---|---|---|
| DONE | body returned normally | `done()`, `await()` returns |
| FAILED | body threw | `await()` / combinators rethrow the exception |
| CANCELLED | cancellation landed | `cancelled()`, `await()` throws `CancelledError` |

Reaching a terminal state is called **landing**; the combinators wait for landings, not for starts.

`Task` is a **handle**: copying it copies the reference, not the task. `id()` is a stable identity
(never recycled); `get_name()` is the diagnostic name you passed. `current_task()` returns the
executing task, or `nullopt` outside a **task context** — the harness chain, done callbacks, and
backend bootstrap code run without one. Leaf waits and synchronization composite waits (`sleep`, `wait_until`, `Event`/`Pulse`/`sv::Edge`
waits, `gather`, and the `Event`-backed primitives `Lock`/`Semaphore`/`Barrier`/`Queue`/`Condition`)
are allowed there; task-lifecycle composite waits (`Task::await`, `wait_for`, `timeout`, `wait`,
`as_completed::next`, `TaskGroup::wait`) end the run.

## Cancellation is cooperative

`task.cancel(msg)` is a **request**, not an execution. It arms a flag and wakes the task;
`CancelledError` is actually thrown at the task's next in-weave blocking point. The task may catch
it, clean up (RAII runs — the stack unwinds through ordinary exception propagation), and even
refuse cancellation by returning normally. Nobody ever kills a simulation process.

- `msg` matches asyncio 3.9+ `Task.cancel(msg)`: whoever awaits the cancelled task sees the same
  message via `CancelledError::msg()`.
- `CancelledError` deliberately does **not** derive from `std::exception`, so a
  `catch (const std::exception&)` backstop cannot swallow it. Catch it as
  `catch (const weave::CancelledError&)` or `catch (...)`.
- Cancellation lands at an in-weave blocking point (`backend_wait` → `port::wait`), where it is
  delivered by throwing `CancelledError`. An in-weave blocking point can also sit under simulator frames:
  a C++ task body calls an SV export, whose import re-enters C++ and blocks there. The exception
  would then have to leave through the consumer's `import "DPI-C"`, which IEEE 1800 forbids. Such
  a point is not a valid cancellation site: catch inside the import and return normally, or
  replace the wait with an `Event` / `sv::Edge` notification.
- When a task is blocked out of weave (another DPI export, an SV wait, a third-party blocking call),
  weave cannot see the wait: `cancel()` only arms the flag and the body keeps running, so no
  exception is raised there and this cancellation cannot by itself cross a DPI boundary. The
  cancellation lands when the task next reaches an in-weave blocking point, or when the body ends
  normally with the flag still armed: the dispatch entry then records CANCELLED instead of DONE (an
  exception from the body still wins and leaves it FAILED). A combinator awaiting the task cannot
  finish before that landing; if the blocking point sits under import frames, the rule above
  applies. To keep the cancellation away from the task, interpose a `shield` proxy between it and the
  combinator; the proxy contract is on the [combinators](api/sync.md#shield) page.
- **Cascade cancellation**: when weave gives up on a group — a `TaskGroup` child failed, a
  `wait_for` timed out — it cancels the siblings together in one pass, usually with an empty
  message, so the original reason is the one that surfaces at the `await`. If the waiter of a
  `TaskGroup::wait()` was itself cancelled and a child failure takes priority, that waiter's
  cancellation is re-armed with its original message: the next blocking point raises
  `CancelledError` with that message, and a normal return ends the task as CANCELLED.

## Events come in three flavours

| Primitive | Remembers a signal? | Use it for |
|---|---|---|
| `Event` | Yes — a **sticky flag**, set until `clear()` | "state became true", one-to-many notification |
| `Pulse` | No — a fire with no waiter present is lost | pure edges, e.g. pacing a loop; the SystemVerilog-only, object-owned `weave_notify` matches native `event` semantics and adds a bounded wait |
| `sv::Edge` | No — like a SystemVerilog `event` | one edge shared by name with the testbench |

`Event::set()` uses **edge semantics** on the waiters: everyone waiting at that instant counts as
woken, even if `clear()` follows immediately. `Pulse::generation()` counts fires so a busy caller
can detect missed edges. `sv::Edge{"clk"}` binds to the SystemVerilog `weave_edge` of the same name
in either creation order; `bound()` reports whether the testbench claimed the name (always false on
the SystemC backend).

## Handles share; they do not copy

`Event`, `Pulse`, `Lock`, `Condition`, `Semaphore`, `Barrier`, `Queue` and friends are handles:
copying one shares the underlying object. Passing a `Queue<int>` into two task bodies by value
gives both tasks the *same* queue. Guards (`LockGuard`, `SemaphoreGuard`) hold their own copy, so
they do not depend on the caller's handle outliving the scope.

## Handoff and barging

`Lock` and `Semaphore` hand off: `release()` transfers the resource to the queue head inside the
same non-suspending call, so a newcomer arriving in that instant cannot jump ahead of the waiters
(**barging**). `Queue` is deliberately different: `put()` wakes a waiter but does not reserve the
item for it, so the woken waiter re-checks the store and a newcomer may take the item first —
asyncio's queue has the same race, and fairness is in wake order, not in delivery. `Condition` re-acquires
through the `Lock`'s FIFO queue, and `Barrier` hands each party its arrival index within the
generation.

## Failure has two grades

- **Recoverable misuse throws.** Protocol errors you can fix and retry — `Lock::release` while not
  held, `Semaphore` over-release, `as_completed::next` with nothing pending, an invalid handle —
  throw `std::logic_error` (or the `Queue*` / `BrokenBarrierError` types) before anything mutates.
- **Proven contract violations end the run.** A task-lifecycle composite wait with no task context,
  `Task::await()` on itself, `TaskGroup::wait()` from its own child, `shield()` on the running task:
  the core prints
  `weave: fatal: <what> (site <file:line>, task N '<name>')`, dumps the **wait graph** — which task
  is blocked on which event right now, the same data `debug::snapshot()` exports — and terminates
  through the backend's failure channel (`$fatal` / `SC_REPORT_FATAL`). There is no exception to
  catch — a swallowed diagnosis is indistinguishable from a slow run.

The exception hierarchy mirrors asyncio: `TimeoutError`, `BrokenBarrierError`,
`QueueEmpty`/`QueueFull`/`QueueShutDown` and `ExceptionGroup` all derive from `std::exception`
(they are ordinary failure paths); `CancelledError` does not (it is a control signal).

Your own unrecoverable verdict — a retry loop that cannot converge, an assumption only the test can
check — ends the run through `weave::fatal(why)`, the same path as the core's violations. Prefer it
to `throw` (catchable, leaves a green-looking run) and to `std::abort()` (skips the transcript).

## Tests register themselves

`WEAVE_TEST(name) { ... }` defines and registers a test body. The backend bootstrap entry point
(SVDPI: `weave_run` in your testbench; SystemC: `weave::sc::run()` in `sc_main`) runs all
registered tests serially in name order; any failure fails the run.
