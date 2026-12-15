# C++ ↔ asyncio

Weave's API semantics **follow asyncio**.

## Mapping

| C++ (weave) | Python (asyncio) | Notes |
|---|---|---|
| `create_task(name, fn)` | `asyncio.create_task(coro)` | fn is a plain function; scheduled, not run immediately |
| `task.await()` | `await task` | FAILED rethrows its exception; CANCELLED throws `CancelledError` |
| `task.cancel(msg)` | `task.cancel(msg)` | Cooperative; msg matches asyncio 3.9+, preserved both on injection and on rethrow at `await` |
| `task.done()` / `task.cancelled()` | `task.done()` / `task.cancelled()` | |
| `task.get_name()` | `task.get_name()` | |
| `task.id()` | `id(task)` | Stable, monotonically increasing, never recycled; -1 for an invalid handle |
| `current_task()` | `asyncio.current_task()` | `optional<Task>`; `nullopt` outside a task context (harness chain, done callbacks); non-suspending |
| `sleep(d)` | `await asyncio.sleep(t)` | `sleep(0_fs)` yields for zero time |
| `now()` | `loop.time()` | Absolute simulation time; no suspension, non-decreasing |
| `time_point` + `wait_until(tp)` | `loop.call_at` | `wait_until(now() + d)` ≡ `sleep(d)`; an expired deadline returns without suspending |
| `Event` | `asyncio.Event` | set/clear races use edge semantics; the flag is sticky |
| `Pulse` | — | Pure edge (no asyncio counterpart, so C++ naming): `fire()` wakes only the waiters present right now and keeps no flag; a fire before your `wait()` is *not* remembered; `generation()` lets a caller reconcile missed edges; the SV side has the same class, `weave_pulse` (`fire` / `wait_pulse` / `wait_pulse_for` / `generation` / `close`, which destroys the event) |
| `sv::Edge` | — | Named cross-language edge (no asyncio counterpart, so C++ naming): `sv::Edge e{"clk"}` binds C++ and the SystemVerilog `weave_edge` to one event by name, in either creation order; `fire()`/`wait()` have `Pulse` semantics (a fire before the peer waits is lost); `bound()` tells whether the testbench claimed the name (false on the SystemC backend) |
| `Lock` | `asyncio.Lock` | FIFO hand-off; `LockGuard` ≡ `async with lock` |
| `Condition` | `asyncio.Condition` | Lock + `wait`/`notify`/`notify_all`; `wait()` re-acquires the lock before returning |
| `Semaphore` | `asyncio.Semaphore` | Counting semaphore; `SemaphoreGuard` ≡ `async with semaphore` |
| `BoundedSemaphore` | `asyncio.BoundedSemaphore` | Same as Semaphore; releasing past the bound throws `std::logic_error` (≡ `ValueError`); `BoundedSemaphoreGuard` ≡ `async with bounded_semaphore` |
| `Barrier` | `asyncio.Barrier` | Fixed-party rendezvous |
| `Queue<T>` | `asyncio.Queue` | FIFO queue; bounded (`maxsize`) or unbounded; waiting calls queue in FIFO order |
| `PriorityQueue<T>` / `LifoQueue<T>` | `asyncio.PriorityQueue` / `asyncio.LifoQueue` | Same API as `Queue`; lowest-first (min-heap ≡ heapq) / last-in-first-out |
| `gather(t1, t2, ...)` | `await asyncio.gather(*aws)` | Default form (throws on first failure) |
| `gather({t1, ...}, return_exceptions)` | `await asyncio.gather(*aws, return_exceptions=True)` | Returns `vector<exception_ptr>`, does not throw early |
| `wait_for(t, d)` | `await asyncio.wait_for(aw, t)` | asyncio 3.12+ timeout semantics; cancelling the *waiter* also cancels and lands `t` |
| `timeout(body, d)` | `async with asyncio.timeout(d)` | Bounds a block of work: the body runs as a child task, `TimeoutError` after it is cancelled and landed; the deadline covers the body's whole execution (no coroutine block to arm) |
| `wait({t1, ...}, return_when, timeout)` | `await asyncio.wait(fs, ...)` | Returns `{done, pending}`; does not cancel child tasks |
| `shield(t)` | `asyncio.shield(aw)` | Returns a proxy task; cancellation/timeout stops at the proxy |
| `as_completed({t1, ...})` | `asyncio.as_completed(fs)` | `next()` blocks and yields in completion order |
| `TaskGroup` + `tg.create_task` / `tg.wait()` | `asyncio.TaskGroup` | Structured concurrency; a child failure cancels siblings and is thrown as `ExceptionGroup` after all have landed |
| `CancelledError` | `asyncio.CancelledError` | Cancel signal; does NOT derive from `std::exception`, check more details in [architecture](architecture.md) |
| `ExceptionGroup` | `ExceptionGroup` (raised by `asyncio.TaskGroup`) | Aggregates a `TaskGroup`'s child failures, in completion order; even a single failure is wrapped |
| `TimeoutError` | `TimeoutError` | Timeout signal; derives from `std::exception` |
| `BrokenBarrierError` | `asyncio.BrokenBarrierError` | Barrier-broken/reset signal; derives from `std::runtime_error` (≡ `RuntimeError`) |
| `QueueEmpty` / `QueueFull` / `QueueShutDown` | `asyncio.QueueEmpty` / `asyncio.QueueFull` / `asyncio.QueueShutDown` | `QueueEmpty`/`QueueFull` by the `*_nowait` forms, `QueueShutDown` also by blocking `put()`/`get()`; derive from `std::runtime_error` (≡ `RuntimeError`) |
| `weave::fatal(why)` | — | Ends the run (no asyncio counterpart, so C++ naming): prints `weave: fatal: <why> (task N '<name>')`, dumps the wait graph and terminates through the backend's failure channel (`$fatal` / `SC_REPORT_FATAL`); never throws, never returns |
| `WEAVE_TEST` + registry | pytest / assorted runners | No asyncio counterpart; driven by the backend bootstrap entry point |

## Model differences

Beyond the mapping table there are four structural differences; most misuse stems from these:

- **Contract violations end the run**: the violations the core can prove are unrecoverable — a
  diagnosed wait cycle (`Task::await()` on itself, `TaskGroup::wait()` from its own child,
  `shield()` on the running task) and a task-lifecycle composite wait with no task context
  — terminate the simulation (`$fatal` / `SC_REPORT_FATAL`) after printing
  `weave: fatal: <what> (site <file:line>, task N '<name>')` and dumping the wait graph. They are
  deliberately not exceptions: a `catch (...)` anywhere would turn a guaranteed hang into a run that
  merely looks slow, and at an ownerless site the unwind would go straight into the simulator
  through the consumer's own DPI export. Misuse the caller can recover from (`Lock`/`Semaphore`
  protocol errors, combinator misuse) still throws `std::logic_error`.
- **No coroutine / await**: the combinators are ordinary blocking calls, not awaitables. Leaf waits
  and synchronization composite waits — `sleep`, `Event`/`Pulse`/`sv::Edge` waits, `gather`, and
  `Lock`/`Semaphore`/`Barrier`/`Queue`/`Condition` — also work without a task context; the
  task-lifecycle composite waits (`Task::await`, `wait_for`, `timeout`, `wait`,
  `as_completed::next`, `TaskGroup::wait`) need one and end the run through the fatal path
  otherwise. Nothing returns a future: the default `gather(...)` blocks until
  the tasks land or the first failure/cancellation and returns nothing.
- **No event loop object**: scheduling is carried by the simulation kernel, and there is no loop
  object to drive or call into. A task created by `create_task` starts running only **after the
  parent reaches its next blocking point (or finishes)**, matching asyncio's `create_task`
  timing.
- **Code blocked out of weave is not cancellable there**: the premise is the same as
  asyncio's — `cancel()` lands only at in-weave blocking points, so a body blocked in another DPI
  export, an SV wait or a third-party blocking call keeps running (state `RUNNING`, no wait-graph
  node), and `wait_for` / `TaskGroup` teardown can only return once it does. What weave adds is that
  the state is visible (the dump shows a `RUNNING` task with no wait node). The escape hatch is
  asyncio's as well: wait on a `shield` proxy (`asyncio.shield`), so cancellation lands on the proxy
  at once while the proxied task keeps running. The deadline differs only when the out-of-weave
  blocking still lets
  the simulator run (an SV wait, a `#delay` inside an import): the timeout legs are driven by the
  simulation kernel, so `wait_for` still fires at `d` and only its landing waits out the block. A
  blocking call that stalls the OS thread freezes the kernel just as it freezes asyncio's loop, so
  neither timeout fires until it returns. Route such a region through `shield` (or convert the
  notification into an `Event` / `sv::Edge`); without a task context, leaf waits and synchronization
  composite waits (including `Lock`, `Semaphore`, `Barrier`, `Queue` and `Condition`) may suspend,
  while task-lifecycle composite waits are fatal. See
  [architecture](architecture.md#out-of-weave-blocking-and-ownerless-waits).
  The mirror image is worse: an in-weave blocking point reached **under** simulator frames (a C++ body
  calls an SV export, which imports back into C++) cannot deliver a cancellation at all, because
  the throw would have to cross the consumer's own `import "DPI-C"` — IEEE 1800 §35.9.2 forbids
  that, and VCS ends the run with `DPI-UED`. An exception must never leave an import: keep
  in-weave blocking points out of imports, or catch there and return normally.

Cancellation itself is shared, not a difference: on both sides `cancel()` only arms a flag and wakes
the task, `CancelledError` is injected at the in-weave blocking point, and the stack unwinds through
ordinary exception propagation, so RAII runs. What weave bans is a hard kill (`process::kill()`, SV
`disable`), which the simulator environment offers and this design refuses.

## Known deviations

- `Barrier` has no `async with` form: a guard cannot hand `wait()`'s index back to the body, which
  Python's `async with barrier` can (it returns `wait()`'s index), so call `wait()` explicitly;
  `abort()`/`reset()` are plain non-suspending member functions even though asyncio spells them
  `async def`.
