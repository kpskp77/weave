# Combinators

**Header:** `<weave/sync.hpp>`

The task-level combinators: `gather`, `wait_for`, `timeout`, `wait`, `shield`, `as_completed`,
`TaskGroup` and `ExceptionGroup`. Their semantics are one-to-one with the asyncio primitives of the
same names, with Python 3.14 as the baseline (asyncio 3.12+ for `wait_for`, 3.11+ for `TaskGroup`,
and 3.15+ for `TaskGroup::cancel`). Every one of them is built on task
bookkeeping plus the single blocking point; none adds a backend dependency.

## At a glance

| Symbol | Result | Rethrows child failures | Cancels children |
|---|---|---|---|
| `gather(tasks...)` | `void` | yes, first failure in completion order | only when gather itself is cancelled |
| `gather(tasks, return_exceptions)` | `std::vector<std::exception_ptr>` | never | only when gather itself is cancelled |
| `wait_for(task, timeout)` | `void` | the task's own failure | on timeout or caller cancellation |
| `timeout(body, limit)` | `void` | body's failure | on timeout or caller cancellation |
| `wait(tasks, when, timeout)` | `WaitResult{done, pending}` | never | never |
| `shield(inner)` | proxy `Task` | at the proxy when the inner task is awaited | stops at the proxy |
| `as_completed(tasks)` | `AsCompleted` | via `next()` → `Task::await()` | never |
| `TaskGroup` | `void` / `ExceptionGroup` | `ExceptionGroup` aggregating all failures | on failure or waiter cancellation |
| `ExceptionGroup` | exception type | — | — |

## `gather`

```cpp
template <typename... Ts>
void gather(Ts&&... tasks);

[[nodiscard]] std::vector<std::exception_ptr>
gather(std::initializer_list<Task> tasks, return_exceptions_t);

inline constexpr return_exceptions_t return_exceptions{};
```

The default form waits for all tasks and rethrows the **first** failure it observes, in completion
order. The other tasks are **not** cancelled — they keep running (cancelling siblings is
`TaskGroup`'s contract). A cancelled child counts as a failure here and throws `CancelledError` in
the caller. If `gather` itself is cancelled, it first cancels every unfinished task, then throws
`CancelledError`.

The argument form takes the handles by forwarding reference, so temporaries work:
`gather(create_task(...), create_task(...))`. Only the handles are copied; the tasks are not.

`gather(..., return_exceptions)` never returns early. Once every task has landed it returns one
`std::exception_ptr` per input, in input order:

| Child state | Element |
|---|---|
| DONE | `nullptr` |
| FAILED | the child's exception |
| CANCELLED | an `exception_ptr` wrapping `CancelledError` |

The result must be consumed. Ignoring it waits a whole round and drops every child failure. If this
form's `gather` is itself cancelled, it follows the default form: cancel all unfinished tasks, then
propagate `CancelledError`.

## `wait_for` and `timeout`

```cpp
void wait_for(const Task& task, duration timeout);
void timeout(std::function<void()> body, duration limit);
template <typename F> void timeout(F&& body, duration limit);
```

`wait_for` blocks until `task` lands or the timeout expires:

- the task lands first — return normally, or rethrow its failure;
- the timeout expires — cancel the task, **wait for the cancellation to land**, then throw
  `TimeoutError`;
- the caller is cancelled — cancel the awaited task, wait for its landing, then rethrow the
  caller's `CancelledError` unchanged (the cascade carries no message). The task is never left
  running behind a cancelled waiter; the responsibility for it belongs to `wait_for`.

`timeout(body, limit)` spawns `body` as a child task and waits for it with `wait_for`: it returns
when the body lands, rethrows the body's failure, or cancels the body, waits for it to land, and
throws `TimeoutError`. Calling-side cancellation propagates through `wait_for`, so the body is
taken down with the caller. This is a deviation from
`asyncio.timeout`, where the deadline covers the enclosing block's awaits; here it covers the body's
whole execution, which is identical for the idiomatic one-call-per-block use and needs no coroutine
machinery. `limit <= 0` gives the body no time beyond the current simulation instant: it is started
and immediately bounded, so a body that cannot finish at that instant is cancelled and `TimeoutError`
is thrown.

## `wait`

```cpp
enum class ReturnWhen { ALL_COMPLETED, FIRST_COMPLETED, FIRST_EXCEPTION };

struct WaitResult {
  std::vector<Task> done;     // terminal, input order preserved
  std::vector<Task> pending;  // not finished, input order preserved
};

WaitResult wait(std::initializer_list<Task> tasks,
                ReturnWhen return_when = ReturnWhen::ALL_COMPLETED,
                std::optional<duration> timeout = std::nullopt);
```

`wait` is the non-throwing, non-cancelling sibling of `gather`: it only groups tasks by their state
at a moment and never rethrows a child exception. `FIRST_EXCEPTION` returns early on a **FAILED**
task only; `CANCELLED` does not count as an exception here (matching CPython's
`not f.cancelled() and f.exception() is not None`). On timeout the tasks are grouped by their state
at that instant; nothing is cancelled.

`std::nullopt` (the default) means no timeout. `duration{}` (zero) is special-cased to an immediate
snapshot: no blocking, no yield, even if every task is already done. Non-positive durations behave
the same way. If the waiter itself is cancelled, `CancelledError` propagates and the child tasks are
unaffected.

## `shield`

```cpp
[[nodiscard]] Task shield(Task& inner);
```

`shield(inner)` returns a proxy task. Waiting on the proxy has the same outcome as `inner.await()`:
when `inner` finishes normally the proxy returns, and when it fails the proxy rethrows the same
exception.

The difference is cancellation. `Task::await` itself never propagates the waiter's cancellation to
the awaited task, so plain `await()` does not need a shield. Combinators that cancel the tasks they
wait on — a `wait_for` timeout, a `gather` cascade, `TaskGroup` teardown — would cancel `inner` if
handed `inner` directly. Handing them `shield(inner)` makes them cancel the proxy instead: the proxy
lands CANCELLED while `inner` keeps running and can still be awaited later. Calling `cancel()`
directly on the proxy stops at the proxy layer too.

Shield is also how a body in out-of-weave blocking — another DPI export, an SV wait, a
third-party blocking call — is kept composable: everyone waits on the proxy, so `wait_for` and
`TaskGroup` teardown keep their landing guarantees while the worker runs on. This is not limited to
out-of-weave blocking: cancellation aimed at the proxy does not reach an inner task parked at an
in-weave blocking point either; a cancellation issued directly on `inner` still lands there.
Shielding the **calling** task is a diagnosed wait cycle (the proxy would wait for the caller, which
waits for the proxy) and ends the run, like `Task::await()` on itself.

## `as_completed`

```cpp
class AsCompleted {
 public:
  [[nodiscard]] bool pending() const noexcept;
  [[nodiscard]] Task next();
};

AsCompleted as_completed(std::initializer_list<Task> tasks);
```

`pending()` reports whether `next()` still has a task to return. It neither blocks nor consumes a task. A task counts until `next()` returns it, so completed tasks still in the queue keep it true; it turns false only after the last task has been produced, when another `next()` throws `std::logic_error`.

`next()` blocks until the next task completes and returns it in completion order. The returned task
is already terminal, so `.await()` immediately yields its result or rethrows its exception — and the
caller must do so, or the failure is dropped. Cancelled tasks are produced too; `await()` on one
throws `CancelledError`. Calling `next()` after everything has been produced throws
`std::logic_error`. Cancellation only interrupts `next()` itself: the completed queue and the child
tasks are unaffected. Intended for a single consumer.

## `TaskGroup`

```cpp
class TaskGroup {
 public:
  TaskGroup();

  Task create_task(std::string name, std::function<void()> body);
  template <typename F> Task create_task(std::string name, F&& body);

  void cancel(std::string msg = {});
  void wait();
};
```

Structured concurrency. Children are created with the group's `create_task`; `wait()` blocks until
all of them finish:

- all finished, successfully or cancelled externally — return normally;
- any **FAILED** — the first failure cancels all unfinished siblings; once every child has landed,
  `wait()` throws an `ExceptionGroup` aggregating **every** child failure, including failures that
  landed during the drain. Children that had already landed before `wait()` replay in creation
  order;
- the waiter is cancelled — cascade-cancel all unfinished children (with an empty message), wait for
  them to land; if no child failed, throw `CancelledError`, otherwise child failures take priority
  and `wait()` throws an `ExceptionGroup` while keeping the waiter's cancellation armed. The group
  re-arms it with the same message, preserving the waiter's cancellation reason (a deliberate
  deviation from asyncio 3.14, which drops the message). The next blocking point throws
  `CancelledError` with that message, and returning without another blocking point ends the task as
  cancelled.

A child cancelled **externally** is not a failure and does not trigger sibling cancellation.
`cancel(msg)` actively cancels all unfinished children from outside, with the same `msg` semantics
as `Task::cancel`; the completion order and terminal states seen by `wait()` are unaffected. It
matches Python 3.15's `TaskGroup.cancel()`, an extension beyond the 3.14 baseline.

After `wait()`, calling `create_task` or `wait()` again throws `std::logic_error`. Calling `wait()`
from one of the group's own children ends the run (a diagnosed wait cycle). There is no
`async with` counterpart: a C++ group is an ordinary object whose `wait()` is the join.

### `ExceptionGroup`

```cpp
class ExceptionGroup : public std::exception {
 public:
  explicit ExceptionGroup(std::vector<std::exception_ptr> exceptions);
  const std::vector<std::exception_ptr>& exceptions() const noexcept;
  const char* what() const noexcept override;
  ~ExceptionGroup() override;
};
```

Aggregates a `TaskGroup`'s child failures. `exceptions()` returns them in completion order. Even a
single failure is wrapped — the group **is** the exception `TaskGroup::wait()` throws. `what()`
reads `unhandled errors in a weave::TaskGroup (N sub-exceptions)`. It derives from `std::exception`
(asyncio's `ExceptionGroup` derives from `Exception`), so a generic `catch (const std::exception&)`
backstop handles it, unlike `CancelledError`.

## Example: a group and its failures

```cpp
#include <stdexcept>
#include <string>

#include <array>
#include <vector>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(task_group_demo) {
  int total = 0;
  TaskGroup group;
  group.create_task("a", [&] { total += 1; });
  group.create_task("b", [&] { total += 2; });
  group.wait();
  if (total != 3) throw std::logic_error("task_group_demo: wrong total");

  TaskGroup failing;
  failing.create_task("bad", [] { throw std::runtime_error("boom"); });
  try {
    failing.wait();
    throw std::logic_error("task_group_demo: failure was swallowed");
  } catch (const ExceptionGroup& errors) {
    if (errors.exceptions().size() != 1) {
      throw std::logic_error("task_group_demo: wrong failure count");
    }
  }
}
```

## Example: timeout and shield

```cpp
WEAVE_TEST(timeout_demo) {
  Task slow = create_task("slow", [] { sleep(10_ns); });
  try {
    wait_for(slow, 1_ns);
    throw std::logic_error("timeout_demo: slow task was not cancelled");
  } catch (const TimeoutError&) {
    // expected: wait_for cancelled it and waited for the landing
  }
  if (!slow.done() || !slow.cancelled()) {
    throw std::logic_error("timeout_demo: task did not land cancelled");
  }

  Task inner = create_task("inner", [] { sleep(5_ns); });
  Task proxy = shield(inner);
  try {
    wait_for(proxy, 1_ns);  // cancels the proxy, not the inner task
  } catch (const TimeoutError&) {
    // expected
  }
  if (!proxy.cancelled() || inner.done()) {
    throw std::logic_error("timeout_demo: shield leaked the cancellation");
  }
  inner.await();  // the inner task keeps running and finishes normally
}
```

## Example: wait and as_completed

```cpp
WEAVE_TEST(combinator_demo) {
  Task a = create_task("a", [] {});
  Task b = create_task("b", [] { sleep(1_ns); });

  WaitResult grouped = wait({a, b}, ReturnWhen::ALL_COMPLETED);
  if (grouped.done.size() != 2 || !grouped.pending.empty()) {
    throw std::logic_error("combinator_demo: wrong wait grouping");
  }

  Task c = create_task("c", [] {});
  Task d = create_task("d", [] {});
  AsCompleted order = as_completed({c, d});
  int produced = 0;
  while (order.pending()) {
    Task next = order.next();
    next.await();  // consume the result or rethrow the failure
    ++produced;
  }
  if (produced != 2) throw std::logic_error("combinator_demo: wrong as_completed count");
}
```

## Failures

| Call | Condition | Result |
|---|---|---|
| `gather()` | a child fails/cancels (default form) | that child's `exception_ptr` rethrown |
| `gather()` | gather itself cancelled | unfinished children cancelled, then `CancelledError` |
| `gather(..., return_exceptions)` | any child state | no throw; per-child `exception_ptr` |
| `wait_for` | timeout | task cancelled and landed, then `TimeoutError` |
| `wait_for` | caller cancelled | awaited task cancelled and landed, then `CancelledError` |
| `timeout` | body failure | body's exception rethrown |
| `timeout` | limit expired | body cancelled and landed, then `TimeoutError` |
| `wait` | always | never throws for child state; `CancelledError` only if the waiter is cancelled |
| `shield(inner)` | inner fails | failure rethrown by `proxy.await()` |
| `as_completed::next` | no tasks left | `std::logic_error` |
| `TaskGroup::wait` | any child failure | `ExceptionGroup` with all failures |
| `TaskGroup::wait` | waiter cancelled | children cancelled and landed, then `ExceptionGroup` if any failed (cancellation stays armed), otherwise `CancelledError` |
| `TaskGroup::create_task` / `wait` | after `wait()` | `std::logic_error` |

## Related

- [Task](task.md) — the handle every combinator operates on.
- [Event](event.md) — the wake signal the combinators are built from.
- [Concepts: a simulation process is a coroutine](../concepts.md#a-task-is-a-simulation-process).
- [Architecture: out-of-weave blocking](../architecture.md#blocking-outside-the-task-wait-graph-and-under-simulator-frames).
