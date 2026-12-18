# Tasks

**Header:** `<weave/task.hpp>`

A task is a C++ function (`std::function<void()>`) running in its own simulation process. Creating
one schedules it; the body starts only after the creating task reaches its next blocking point or
finishes. A task ends in exactly one terminal state — **DONE**, **FAILED** or **CANCELLED** — called
its *landing*. Combinators and `await` wait for landings, never for starts.

## At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Task()` | no | — | invalid handle (`valid() == false`, `id() == -1`) |
| `Task::id()` | no | — | — |
| `Task::valid()` | no | — | — |
| `Task::done()` | no | — | `std::logic_error` on an invalid handle |
| `Task::cancelled()` | no | — | `std::logic_error` on an invalid handle |
| `Task::get_name()` | no | — | `std::logic_error` on an invalid handle |
| `Task::await()` | yes, until landing | yes | rethrows the task's failure; `CancelledError` for CANCELLED; fatal without a task context or on self |
| `Task::cancel(msg)` | no | — | `std::logic_error` on an invalid handle |
| `current_task()` | no | — | never throws |
| `create_task(name, body)` | no | — | — |
| `sleep(d)` | yes, for `d` | yes | `CancelledError` |
| `wait_until(time_point)` | yes, until deadline | yes | `CancelledError` |
| `CancelledError` | — | — | a control signal, not a `Task` member |

## `Task`

`Task` is a small value handle: it holds an integer id (`-1` when invalid) and copying it copies the
reference, not the task. All operations on a default-constructed handle — except `id()` and
`valid()` — throw `std::logic_error("weave: invalid task handle")`.

```cpp
class Task {
 public:
  Task() = default;

  [[nodiscard]] int id() const noexcept;
  [[nodiscard]] bool valid() const noexcept;
  [[nodiscard]] bool done() const;
  [[nodiscard]] bool cancelled() const;
  const std::string& get_name() const;

  void await();
  void cancel(std::string msg = {}) const;
};
```

### `id()`, `valid()`

`id()` is the stable identity of the referenced task: unique among all tasks ever created,
monotonically increasing from `1`, never recycled, and equal to the id printed by the backend trace
and by `debug::snapshot()`. `-1` means "no task" (a default-constructed handle or
`current_task()`'s `nullopt` case). `id()` is a diagnostic identity, not a scheduling priority, and
carries no behavioural meaning. `valid()` is exactly `id() > 0`.

### `done()`, `cancelled()`

`done()` is true in any terminal state (DONE, FAILED or CANCELLED), matching `asyncio.Task.done()`.
`cancelled()` is true only for CANCELLED. Both are queries: they never suspend and never wait for
the task to land. A task that has been cancelled but has not yet reached a blocking point is still
`done() == false`.

### `get_name()`

Returns the name passed to `create_task` (or the group's name, for a `TaskGroup` child). The
reference is owned by the task bookkeeping and stays valid for the run; the name is diagnostic and
may repeat.

### `await()`

Blocks until the referenced task lands, then mirrors its outcome:

| Terminal state | `await()` result |
|---|---|
| DONE | returns |
| FAILED | rethrows the task's exception |
| CANCELLED | throws `CancelledError` carrying the task's cancellation message |

A `FAILED` task rethrows the task body's exception instead of reducing the failure to a completed
state: the exception is stored with the task and handed to the waiter at the join point, matching
`await task` in asyncio. Swallowing it here would leave the waiter with a finished task and no
record of what went wrong. Most waiters do not catch it at all — the exception propagates out of
the waiter body, makes that task `FAILED` too, and reaches the test runner. Catch a specific
exception around `await()` only when the waiter has a recovery policy; RAII handles cleanup. If no
waiter, `gather` or other combinator retrieves a `FAILED` task's exception, the test driver reports
it after the test as a warning (see [unretrieved failure
warnings](debug.md#unretrieved-failure-warnings)); this is a warning, not a run failure.

`await()` sits on two cancellation directions, and both surface as `CancelledError` at that call
with different origins. If the awaited task is cancelled, it lands CANCELLED and `await()` throws
that task's `CancelledError`, carrying its cancellation message. If the waiting task is cancelled
while parked in `await()`, then `await()` is the waiter's own in-weave blocking point:
`CancelledError` carrying the waiter's message is injected there and the wait is abandoned, while
the awaited task keeps running. `await()` **never propagates cancellation to the awaited task**;
use `wait_for` when the awaited task must be taken down with the waiter.

Both directions throw the same `CancelledError` type, and the exception carries no source tag;
`msg()` is optional metadata, not a discriminator. The usual pattern is not to branch on provenance:
perform cleanup and rethrow, letting the cancellation propagate. When code genuinely needs
different behavior, express it by design — keep a task alive past its waiter with `shield()`, or
record the state you want to inspect yourself — rather than inferring the source from the caught
exception. `awaited.cancelled()` tells whether the awaited task has landed CANCELLED in a
single-cause case, but when both tasks are cancelled it no longer identifies the exception's
origin.

References: [asyncio task cancellation](https://docs.python.org/3/library/asyncio-task.html#task-cancellation),
[shielding from cancellation](https://docs.python.org/3/library/asyncio-task.html#shielding-from-cancellation),
[Guido van Rossum on asyncio.Semaphore and cancellation](https://gvanrossum.github.io/neopythonic/reasoning-about-asynciosemaphore.html),
[Trio cancellation and timeouts](https://trio.readthedocs.io/en/stable/reference-core.html#cancellation-and-timeouts).

`await()` on a task from outside a task context is a task-lifecycle composite wait without a task
context: the core ends the run through the fatal path rather than throwing. Awaiting **the current task** is likewise
fatal: the task would wait for its own landing, an eternal block no timer can break. Neither is an
exception, because a `catch (...)` must not be able to turn a guaranteed hang into a green run.

### `cancel(msg)`

Requests cooperative cancellation. The call arms a flag, records `msg`, and wakes the task; the
`CancelledError` is injected at the task's **next in-weave blocking point**. The details:

- PENDING — the body never runs; the task lands CANCELLED.
- RUNNING — the flag is armed; `CancelledError(msg)` is thrown at the next in-weave blocking point.
- WAITING — the task is woken immediately and the error is thrown at the in-weave blocking point.
  If that blocking point is `await()`, this is the waiter's own cancellation: the `await()` call
  throws it and the awaited task keeps running.
- Terminal — `cancel()` is a no-op.
- The **first** canceller's message wins; later calls do not replace it. An empty string means plain
  cancellation (`CancelledError::msg() == std::nullopt`).
- `cancel()` is `const`: a `Task` handle's copy does not own the task, and cancelling changes the
  bookkeeping of the referenced task. A `const Task&` can therefore initiate cancellation, which is
  what the combinators' cascade does.
- A task may catch `CancelledError` and refuse it. If it then returns normally the task lands
  **DONE** — the flag was cleared when the error was injected; if it throws, the throw wins and the
  task lands **FAILED**. The opposite case is a cancellation that arrives while the body is in
  out-of-weave blocking: it is never injected, so a normal return lands **CANCELLED**.
- Nothing kills the simulation process: cancellation lands only at an in-weave blocking point, and
  RAII runs during the ordinary stack unwind.

## `create_task()`

```cpp
Task create_task(std::string name, std::function<void()> body);

template <typename F>
Task create_task(std::string name, F&& body);
```

Creates a task and returns its handle. The body is not invoked synchronously: it runs after the
caller reaches its next blocking point (or finishes), matching asyncio's scheduling. The template
overload accepts any nullary callable; a callable that is not invocable with no arguments is
rejected by a `static_assert`.

A task need not be awaited: it may outlive its creator and remain pending until the run ends. A
body must not capture a stack frame that can die before the task lands; capture state by value or
shared ownership, or join the task with `await`/`gather` before that frame returns. The
combinators' drain-before-return rules exist to make joining safe. A task still pending when the
run ends never unwinds its frame, so its local destructors do not run.

## `current_task()`

```cpp
std::optional<Task> current_task() noexcept;
```

Returns the task executing right now, or `nullopt` outside a task context (the harness chain, done
callbacks, backend bootstrap callbacks). It matches `asyncio.current_task()`, including the `None`
case. The query never suspends and never throws, so it is safe in logging and diagnostic code.

## `sleep()`

```cpp
void sleep(duration t);
```

Suspends for simulation time `t`. A zero duration, `sleep(0_fs)`, is a real zero-time **yield**: the
caller is suspended and another ready task may run, but simulation time does not advance. It is the fair way to write a
polling loop; an implementation may not turn it into a no-op. A non-positive duration is treated as
`0` ticks and still yields once.

`sleep` is a leaf wait: it is allowed outside a task context (a testbench process), where it cannot
be cancelled. In an owning task, cancellation armed during the sleep is delivered as
`CancelledError`.

## `wait_until()`

```cpp
void wait_until(time_point deadline);
```

Suspends the caller until backend time reaches `deadline`. It is the absolute-deadline form of
`sleep`: `wait_until(now() + d)` and `sleep(d)` land on the same tick. A deadline at or before
`now()` returns **without suspending** — not even a zero-time yield. Use `sleep(0_fs)` when the intent
is to hand control to another ready task.

`wait_until` is the same kind of leaf wait as `sleep`: it is legal outside a task context, where it
cannot be cancelled. For an owning task, a cancellation armed while it waits is delivered as
`CancelledError` at this call.

```cpp
WEAVE_TEST(pacing_demo) {
  const duration period = 100_ns;
  const duration total = 8 * period;
  const time_point deadline = now() + total;

  int ticks = 0;
  while (now() + period <= deadline) {
    wait_until(now() + period);
    ++ticks;
  }

  // Each iteration suspends for exactly one period: 800 ns / 100 ns = 8.
  if (ticks != 8) throw std::logic_error("pacing_demo: expected 8 periods");
}
```

## `CancelledError`

```cpp
struct CancelledError {
  virtual ~CancelledError() = default;
  virtual const char* what() const noexcept;
  std::optional<std::string_view> msg() const noexcept;
};
```

The cancellation signal, corresponding to `asyncio.CancelledError`. It deliberately does **not**
derive from `std::exception`: a generic `catch (const std::exception&)` backstop must not swallow
cancellation, because a swallowed cancellation would make the task look DONE and corrupt the
judgement of `gather`, `TaskGroup` and `wait_for`. Catch it as `catch (const weave::CancelledError&)`
or `catch (...)`.

- `msg()` is `nullopt` for a plain cancellation and the canceller's text otherwise.
- The view returned by `msg()` is valid only for the lifetime of the throw that carried the
  exception; copy it if it must outlive the handler.
- `what()` returns the message, or `"weave::CancelledError"` when there is none.
- The type is cheap to throw: nothrow copy and destruction, no heap members. It is polymorphic so
  that cross-DSO catches match; do not rely on it being trivially copyable.

## Example

```cpp
#include <stdexcept>
#include <string>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(task_demo) {
  Event ready;
  std::string result;

  Task worker = create_task("worker", [&ready, &result] {
    sleep(10_ns);
    result = "done";
    ready.set();
  });

  // The wait returning proves the worker passed its blocking point and published `result`.
  ready.wait();

  // Landing is separate from setting the event: await waits for the terminal state.
  worker.await();

  if (result != "done") throw std::logic_error("task_demo: result not published");
  if (!worker.done() || worker.cancelled()) throw std::logic_error("task_demo: wrong terminal state");
}
```

Cancellation is a request, not a guarantee that the task stops immediately:

```cpp
Task slow = create_task("slow", [] {
  try {
    sleep(1_us);
  } catch (const CancelledError&) {
    // Cleanup runs during the unwind; rethrow to land CANCELLED.
    throw;
  }
});

sleep(0_fs);              // let `slow` start and reach its sleep
slow.cancel("shutdown");  // injected at the sleep
slow.await();             // throws CancelledError("shutdown")
```

## Failures

| Operation | Condition | Result |
|---|---|---|
| any member except `id()`/`valid()` | invalid handle (`id() <= 0`) | `std::logic_error` |
| `await()` | called outside a task context | run ends via the fatal path |
| `await()` | called on the current task | run ends via the fatal path |
| `await()` | task FAILED | rethrows the task's exception |
| `await()` | task CANCELLED | `CancelledError` |
| `await()` | waiter cancelled | `CancelledError`; the awaited task is not cancelled |
| `sleep()` | task cancelled while sleeping | `CancelledError` |
| `wait_until()` | task cancelled while waiting | `CancelledError` (owning task only) |
| `cancel()` | called on an already-terminal task | no effect |

At an in-weave blocking point under simulator frames — a weave wait entered from inside an
`import "DPI-C"` — the wait is still owned and cancellable, but the `CancelledError` must be caught
before the import returns: no exception may leave an import. See [architecture](../architecture.md#blocking-outside-the-task-wait-graph-and-under-simulator-frames).

## Related

- [Time](time.md) — `duration`, `time_point` and `now()`.
- [Event](event.md) — ordering work without polling.
- [Combinators](sync.md) — `gather`, `wait_for`, `TaskGroup` and their cancellation cascades.
- [Diagnostics](debug.md) — `debug::snapshot()` reports what every task is blocked on.
- [Concepts: task lifecycle](../concepts.md#tasks-have-a-lifecycle) and
  [cancellation](../concepts.md#cancellation-is-cooperative).
