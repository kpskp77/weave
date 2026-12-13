# Weave user guide

English | [简体中文](zh/user-guide.md)

For someone writing a test program against the weave API. It builds the concepts first, then walks
the public API domain by domain. What weave is and how to get it running:
[README](https://github.com/kpskp77/weave/blob/main/README.md); why the implementation is shaped
this way: [architecture](architecture.md); backend integration: [backends](backends.md).

## Concepts

### A task is a simulation process

A **task** is a C++ function running in its own simulation process — an SV process under the SVDPI
backend, an SC_THREAD under the SystemC backend. Tasks are cooperative: exactly one runs at any CPU
instant, and it runs uninterrupted until it reaches a **blocking point** (see below). Nothing
preempts it, and no other task can observe its local state mid-execution.

Consequences you can rely on:

- Code between two blocking points is **atomic** with respect to other tasks. Shared state needs no
  mutex, no `std::atomic`, no lock-free tricks — ordinary reads and writes suffice.
- There is no data race to defend against, only **ordering** to arrange: use an `Event`, a `Queue`,
  or another primitive to sequence work, never a guessed delay.

### Suspension happens only at blocking points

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

`sleep(0)` is the explicit yield: it suspends for zero simulation time, letting other ready tasks
run, and is the fair way to write a polling loop.

### Time is simulation time

All times are **simulation time**, stored as int64 femtoseconds (≈ 2.56 h ceiling). Literals build
durations: `100_ns`, `1_us`, `500_ps`. The backend tick (1 ps on both shipped backends) is the
resolution: `now()` does not advance between two blocking points of one task, because the body runs
in zero simulation time. A body that leaves weave's suspension model is the exception — a foreign
block (see [architecture](architecture.md#suspension-outside-weave-foreign-blocking-and-ownerless-waits))
lets the clock run on while nobody is waiting on it.

- `now()` — read the clock; callable from anywhere, never suspends, never decreases.
- `wait_until(deadline)` — suspend until an absolute `time_point`; an expired deadline returns
  immediately, without even a yield.
- Arithmetic on durations throws on overflow instead of wrapping (`std::overflow_error`,
  `std::domain_error` for division by zero). An out-of-range literal is a compile error.

### Tasks have a lifecycle

`create_task(name, body)` **schedules** a task; the body does not run until the current task reaches
its next blocking point — the same timing as asyncio's `create_task`. A task moves through
`PENDING → RUNNING → (WAITING ⇄ RUNNING) → terminal state`:

| Terminal state | Reached when | Observed by |
|---|---|---|
| DONE | body returned normally | `done()`, `await()` returns |
| FAILED | body threw | `await()` / combinators rethrow the exception |
| CANCELLED | cancellation landed | `cancelled()`, `await()` throws `CancelledError` |

`Task` is a **handle**: copying it copies the reference, not the task. `id()` is a stable identity
(never recycled); `get_name()` is the diagnostic name you passed. `current_task()` returns the
executing task, or `nullopt` outside a **task context** — the harness chain, done callbacks, and
backend bootstrap code run without one. Event-based waits (`sleep`, `Event`/`Pulse`/`sv::Edge`
waits, `gather`, and the `Event`-backed primitives `Lock`/`Semaphore`/`Barrier`/`Queue`/`Condition`)
are allowed there; task-lifecycle calls (`Task::await`, `wait_for`, `timeout`, `wait`,
`as_completed::next`, `TaskGroup::wait`) end the run.

### Cancellation is cooperative

`task.cancel(msg)` is a **request**, not an execution. It arms a flag and wakes the task;
`CancelledError` is actually thrown at the task's next blocking point. The task may catch it,
clean up (RAII runs — the stack unwinds through ordinary exception propagation), and even refuse
cancellation by returning normally. Nobody ever kills a simulation process.

- `msg` matches asyncio 3.9+ `Task.cancel(msg)`: whoever awaits the cancelled task sees the same
  message via `CancelledError::msg()`.
- `CancelledError` deliberately does **not** derive from `std::exception`, so a
  `catch (const std::exception&)` backstop cannot swallow it. Catch it as
  `catch (const weave::CancelledError&)` or `catch (...)`.
- A task blocked in a suspension weave cannot see (another DPI export, an SV wait, a third-party
  blocking call) receives the cancellation only when it next reaches a weave blocking point; route
  such a region through `shield` if combinators must keep their landing guarantees. asyncio has the
  same shape: a cancellation lands only where a coroutine suspends, so a task blocked in synchronous
  code or in an executor thread keeps running too.

### Events come in three flavours

| Primitive | Remembers a signal? | Use it for |
|---|---|---|
| `Event` | Yes — the flag is sticky until `clear()` | "state became true", one-to-many notification |
| `Pulse` | No — a fire with no waiter present is lost | pure edges, e.g. pacing a loop; `weave_pulse` is its twin on the SV side |
| `sv::Edge` | No — like a SystemVerilog `event` | one edge shared by name with the testbench |

`Event::set()` uses edge semantics on the waiters: everyone waiting at that instant counts as woken,
even if `clear()` follows immediately. `Pulse::generation()` counts fires so a busy caller can
detect missed edges. `sv::Edge{"clk"}` binds to the SystemVerilog `weave_edge` of the same name in
either creation order; `bound()` reports whether the testbench claimed the name (always false on
the SystemC backend).

### Handles share; they do not copy

`Event`, `Pulse`, `Lock`, `Condition`, `Semaphore`, `Barrier`, `Queue` and friends are handles:
copying one shares the underlying object. Passing a `Queue<int>` into two task bodies by value
gives both tasks the *same* queue. Guards (`LockGuard`, `SemaphoreGuard`) hold their own copy, so
they do not depend on the caller's handle outliving the scope.

### Failure has two grades

- **Recoverable misuse throws.** Protocol errors you can fix and retry — `Lock::release` while not
  held, `Semaphore` over-release, `as_completed::next` with nothing pending, an invalid handle —
  throw `std::logic_error` (or the `Queue*` / `BrokenBarrierError` types) before anything mutates.
- **Proven contract violations end the run.** A task-lifecycle blocking call with no task context,
  `Task::await()` on itself, `TaskGroup::wait()` from its own child, `shield()` on the running task:
  the core prints
  `weave: fatal: <what> (site <file:line>, task N '<name>')`, dumps the wait graph and terminates
  through the backend's failure channel (`$fatal` / `SC_REPORT_FATAL`). There is no exception to
  catch — a swallowed diagnosis is indistinguishable from a slow run.

The exception hierarchy mirrors asyncio: `TimeoutError`, `BrokenBarrierError`,
`QueueEmpty`/`QueueFull`/`QueueShutDown` and `ExceptionGroup` all derive from `std::exception`
(they are ordinary failure paths); `CancelledError` does not (it is a control signal).

Your own unrecoverable verdict — a retry loop that cannot converge, an assumption only the test can
check — ends the run through `weave::fatal(why)`, the same path as the core's violations. Prefer it
to `throw` (catchable, leaves a green-looking run) and to `std::abort()` (skips the transcript).

### Tests register themselves

`WEAVE_TEST(name) { ... }` defines and registers a test body. The backend bootstrap entry point
(SVDPI: `weave_run` in your testbench; SystemC: `weave::sc::run()` in `sc_main`) runs all
registered tests serially in name order; any failure fails the run.

## Terminology

| Term | Meaning |
|---|---|
| blocking point | A call that suspends the current task (see the concept section for the list) |
| task context | "A weave task is executing here"; required by every blocking call |
| landing | A task reaching a terminal state; combinators wait for landings, not for starts |
| terminal state | DONE / FAILED / CANCELLED — the end of a task's lifecycle |
| handle semantics | Copies of the object share one underlying instance |
| sticky flag | A set state that persists until explicitly cleared (`Event`) |
| edge semantics | Only waiters present at the signal instant are woken; nothing is latched (`Pulse`, `sv::Edge`) |
| cascade cancellation | Cancelling a group of related tasks together, usually without a message |
| hand-off | `release()` passing ownership directly to the queue head, inside the same call |
| barging | A newly arriving caller taking a resource ahead of queued waiters; weave primitives prevent it |
| ownerless wait | An event-based wait outside a task context (e.g. a testbench process); not cancellable, but reported by `debug::snapshot()` and boundable with the primitive's timeout form (e.g. `Event::wait(duration)`) |
| wait graph | Which task is blocked on which event right now; `debug::snapshot()` exports it |
| proxy task | The task `shield()` returns: mirrors the inner task but absorbs cancellation |
| generation | `Pulse`'s fire counter, for detecting missed edges |

## API walkthrough

One page per public header, in include order. Signatures are the complete public surface; the
note under each is the part of the contract most often misread.

### Recipes

- [Tasks](guide/tasks.md) — first test, concurrency, timeouts, data passing, mutual exclusion,
  rendezvous, SV edges, completion order, cancellation, hang diagnosis.

### Public headers

- [`<weave/time.hpp>` — time](guide/time.md)
- [`<weave/task.hpp>` — tasks](guide/task.md)
- [`<weave/event.hpp>` — Event and Pulse](guide/event.md)
- [`<weave/locks.hpp>` — Lock, LockGuard, Condition](guide/locks.md)
- [`<weave/queue.hpp>` — Queue, PriorityQueue, LifoQueue](guide/queue.md)
- [`<weave/semaphore.hpp>` — Semaphore, BoundedSemaphore, guards](guide/semaphore.md)
- [`<weave/barrier.hpp>` — Barrier](guide/barrier.md)
- [`<weave/sync.hpp>` — combinators](guide/sync.md)
- [`<weave/debug.hpp>` — diagnostics and the last resort](guide/debug.md)
- [`<weave/sv.hpp>` — cross-language edges](guide/sv.md)
- [`<weave/test.hpp>` + `<weave/sc.hpp>` — tests and bootstrap](guide/test.md)

## Limitations

What weave will not do for you:

- **No DUT access.** Signal reads/writes, bus drivers and monitors, UVM components,
  transactions/coverage, TLM — those belong to SystemVerilog/UVM/SystemC; weave orchestrates C++
  behaviour beside them.
- **No preemption and no process kill.** Cancellation lands only at weave blocking points; a task
  stuck in a foreign blocking call stays stuck until it returns. There is no way to tear a running
  task down mid-call.
- **No cancellation under a simulator frame.** A weave blocking point reached inside a consumer's
  `import "DPI-C"` (C++ body → SV export → C++ import) cannot deliver a cancellation: the throw
  would cross the DPI boundary, which IEEE 1800 §35.9.2 forbids (VCS reports `DPI-UED` and ends the
  run). Keep blocking points in pure-C++ frames, or catch inside the import and return normally.
- **No deadlock proof.** `debug::snapshot()` shows who is blocked on what; it cannot prove a cycle,
  because who should wake an `Event` is not recorded.
- **No coroutine syntax.** The combinators are ordinary blocking calls, not awaitables; nothing
  returns a future, and `gather`'s default form returns nothing.
- **No `async with barrier`.** A guard cannot hand `wait()`'s index back to the body.
- **Simulation time only.** `now()`/`sleep()` speak simulation time; wall-clock time is the
  simulator's business. The duration ceiling is ≈ 2.56 h of simulation time (int64 femtoseconds).
- **Single consumer for `as_completed`.** Concurrent `next()` calls from several tasks are not
  supported.
