# Weave user guide

English | [简体中文](user-guide_zh.md)

For someone writing a test program against the weave API. It builds the concepts first, then walks
the public API domain by domain. What weave is and how to get it running: [README](../README.md);
why the implementation is shaped this way: [architecture](architecture.md); backend integration:
[backends](backends.md).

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
| `Pulse` | No — a fire with no waiter present is lost | pure edges, e.g. pacing a loop; the testbench's twin is `weave_pulse` |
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

## Tasks

### Write and run your first test

Goal: a test that runs on both backends.

```cpp
#include <weave/weave.hpp>
using namespace weave;
using namespace weave::literals;

WEAVE_TEST(first_test) {
    Event done;
    auto t = create_task("worker", [&] {
        sleep(100_ns);
        done.set();
    });
    done.wait();      // Blocks until the worker sets the event
    t.await();        // Reap the task: rethrows if it failed
}
```

Success looks like: the backend bootstrap reports PASSED. Under SystemC the entry point is
`int sc_main(int, char**) { return weave::sc::run(); }`; under SVDPI your testbench compiles
`sv/weave_pkg.sv` and calls `weave_run(status)`.

### Run work concurrently and wait for all of it

Goal: start several tasks, wait until all have landed, fail fast on the first failure.

```cpp
auto t1 = create_task("tx",  [&] { /* ... */ });
auto t2 = create_task("mon", [&] { /* ... */ });
gather(t1, t2);   // Blocks; rethrows the first failure, siblings keep running
```

Success looks like: `gather` returns, meaning every task reached a terminal state. If you need the
exceptions instead of a rethrow, use the second form:
`auto results = gather({t1, t2}, return_exceptions);` — a `std::vector<std::exception_ptr>` in
input order, and it must be consumed.

### Bound a block of work with a timeout

Goal: a piece of work must finish within a budget, or the test fails.

```cpp
try {
    timeout([&] { handshake(); }, 1_us);
} catch (const TimeoutError&) {
    // The body was cancelled and has landed; report or retry here
}
```

Success looks like: either the body completed, or `TimeoutError` was thrown *after* the body was
cancelled and landed — nothing is left running. `timeout(body, d)` ≡ spawning the body as a task
plus `wait_for(task, d)`; the deadline covers the body's whole execution. The same guarantee holds
when the *caller* is cancelled while waiting: the child is taken down first.

### Pass data between tasks

Goal: a producer/consumer pipeline with backpressure and completion accounting.

```cpp
Queue<int> q(8);                       // Bounded: put() suspends when full
auto prod = create_task("prod", [&] {
    for (int i = 0; i < 100; ++i) q.put(i);
});
auto cons = create_task("cons", [&] {
    for (int i = 0; i < 100; ++i) {
        int v = q.get();
        /* process v */
        q.task_done();
    }
});
gather(prod, cons);
q.join();   // Returns once every put item was task_done()'d
```

Success looks like: `join()` returns. Variants: `Queue(maxsize)` for a bound (0 = unbounded),
`PriorityQueue<T>` for lowest-first, `LifoQueue<T>` for last-in-first-out, `*_nowait` forms that
throw `QueueFull`/`QueueEmpty` instead of blocking, and `shutdown()` to close the queue and release
blocked waiters with `QueueShutDown`.

### Protect shared state

Goal: a critical section that survives cancellation.

```cpp
Lock lock;
auto t = create_task("updater", [&] {
    LockGuard guard(lock);   // acquire() on construction, release() on destruction
    shared_state += 1;       // Atomic w.r.t. other tasks: no blocking point here
});                          // Releases even if CancelledError unwinds the scope
```

Success looks like: the invariant on `shared_state` holds no matter how tasks interleave. Use
`Semaphore`/`SemaphoreGuard` for a permit count, `BoundedSemaphore` when over-release must throw,
and `Condition` (`acquire`/`wait`/`notify`, or `wait_for(pred)`) when you must wait for a predicate
on the protected state. `Condition::wait()` re-acquires the lock before returning — including on
the cancellation path.

### Rendezvous a fixed number of parties

Goal: N tasks meet at a point and proceed together.

```cpp
Barrier barrier(3);
auto worker = [&](int id) {
    std::size_t arrival = barrier.wait();  // Blocks until all 3 arrive
    if (arrival == 0) elect_leader();
};
```

Success looks like: every party's `wait()` returns a distinct index in `[0, parties)`. The barrier
is reusable across generations. `abort()` breaks it (current and later waiters throw
`BrokenBarrierError`, and the broken state is sticky); `reset()` starts a fresh generation.
Cancelling one waiter does not break the barrier — releasing the others is your job via
`abort()`/`reset()`.

### Synchronize with the SystemVerilog testbench

Goal: one edge, fired and awaited from both languages.

```cpp
// C++ side
sv::Edge clk{"clk"};
clk.wait();          // Blocks until the testbench fires the edge
```

```systemverilog
// Testbench side (sv/weave_edge.svh)
weave_edge clk = new("clk");
clk.fire();          // Fire and wait only through the object: its id_ stays private
```

Neither language can wait forever on purpose: both sides offer a bounded wait for when nobody fires.

```cpp
bool hit = clk.wait(10_ns);  // false when the bound expired first
```

```systemverilog
bit hit;
clk.wait_edge_for(weave_ns(10), hit);  // A duration in fs: 10_ns on the C++ side is weave_ns(10)
```

Success looks like: both sides observe the same edges. The name is the binding — creation order
does not matter, and `bound()` tells the C++ side whether the testbench claimed the name. Edges are
not latched: a fire with no waiter present is lost, exactly like `->e` on an SV event.

A wait handle that a transient object owns needs the other shape: an event of its own instead of a
shared name. `weave_pulse` is that twin of `Pulse` on the testbench side.

```systemverilog
weave_pulse p = new();          // Its own event; nothing is shared by name
p.fire();                       // Wakes the waiters present right now
p.wait_pulse();                 // Returns on a fire or a close
p.wait_pulse_for(weave_ns(10), hit);  // hit = a fire landed inside the bound
p.close();                      // Release the waiters, then destroy the event; never suspends
```

### React to work in completion order

Goal: process results as they arrive, not in creation order.

```cpp
auto ac = as_completed({t1, t2, t3});
while (ac.pending()) {
    Task t = ac.next();   // Blocks until the next task lands
    t.await();            // Terminal already: yields the result or rethrows
}
```

Success looks like: each iteration handles one finished task. Alternatives: `wait({t1, t2},
ReturnWhen::FIRST_COMPLETED, timeout)` groups tasks into `{done, pending}` without rethrowing
anything and without cancelling anything; `gather` waits for all.

### Survive cancellation cleanly

Goal: a task that gets cancelled mid-flight leaves no mess.

```cpp
auto t = create_task("worker", [&] {
    LockGuard guard(lock);          // RAII releases on unwind
    try {
        ev.wait();
    } catch (const weave::CancelledError&) {
        cleanup();                  // Optional: tidy up...
        throw;                      // ...then let cancellation proceed
    }
});
wait_for(t, 5_us);                  // Or a TaskGroup teardown: cancellation lands here
```

Success looks like: after `wait_for` throws `TimeoutError` (or the group teardown finishes), the
task has landed and every guard released. Rules of thumb: catch `CancelledError` only to clean up
and rethrow; never let a `catch (const std::exception&)` near it (it cannot catch it — that is the
point); use `shield(t)` when a combinator's cascade must not reach a long-running worker.

### Diagnose a hang, and end a run on your own verdict

Goal: find out who is stuck, then stop the simulation with a readable report.

```cpp
weave::debug::dump("hang?");            // One line per waiter through simlog
auto snap = weave::debug::snapshot();   // Or inspect the wait graph yourself
// ... when the verdict is in:
weave::fatal("retry loop cannot converge");
```

Success looks like: the transcript shows `weave: fatal: <why> (task N '<name>')` followed by the
wait-graph dump, and the simulator ends through its own failure channel. Neither `snapshot()` nor
`dump()` suspends or changes state, so both are safe from done callbacks and the harness chain. A
snapshot describes a hang; it cannot prove a cycle — who should wake an `Event` is not recorded
anywhere.

## API walkthrough

One subsection per public header, in include order. Signatures are the complete public surface;
the note under each is the part of the contract most often misread.

### `<weave/time.hpp>` — time

```cpp
class duration { /* int64 femtoseconds */ };
namespace literals { operator""_fs/_ps/_ns/_us/_ms/_s; }
duration operator+ - * / ...;                 // Overflow throws; float operands deleted
class time_point { ... };                     // Deadline: duration since simulation start
time_point now() noexcept;
void wait_until(time_point deadline);         // Absolute deadlines need time_point(duration)
```

The subtle part: `wait_until` with an expired deadline returns **without suspending** — not even a
zero-time yield; write `sleep(0)` when you mean "let someone else run". Non-positive durations
passed to `sleep`/`wait_for` clamp to zero ticks, which still yields once.

`now()` returns a `time_point`, and `time_point`'s duration constructor is explicit: `wait_until(5_ms)`
does not compile, `wait_until(now() + 5_ms)` and `wait_until(time_point(5_ms))` both do. Subtracting
two time points yields the elapsed `duration`, so `now() - start` measures while `deadline - now()`
is the remaining time.

### `<weave/task.hpp>` — tasks

```cpp
class Task {
  void await();                 // FAILED rethrows; CANCELLED throws CancelledError
  void cancel(std::string msg = {}) const;
  bool done() const;  bool cancelled() const;  bool valid() const noexcept;
  int id() const noexcept;      // Stable, never recycled; -1 when invalid
  const std::string& get_name() const;
};
std::optional<Task> current_task() noexcept;
Task create_task(std::string name, std::function<void()> body);
void sleep(duration t);
struct CancelledError { /* not a std::exception */ };
```

The subtle part: `create_task` only schedules — the body first runs after your next blocking point,
so state you set up after `create_task` but before suspending is already visible to the child.

### `<weave/event.hpp>` — Event and Pulse

```cpp
class Event { void wait(); bool wait(duration); void set(); void clear() noexcept;
              bool is_set() const noexcept; };
class Pulse { void wait(); bool wait(duration); void fire();
              std::uint64_t generation() const noexcept; };
```

The subtle part: `Event::set()` snapshots its waiters — a `clear()` immediately after does not
un-wake them. `Pulse::wait()` never sees a fire that happened before it; there is nothing to
"consume". The bounded overload returns `true` when released by the signal and `false` when the
timeout expired; a non-positive bound never suspends (an already-set `Event` still answers `true`).
A cancelled task still gets `CancelledError` there, never a `false`.

### `<weave/locks.hpp>` — Lock, LockGuard, Condition

```cpp
class Lock { void acquire(); void release(); bool locked() const noexcept; };
class LockGuard { explicit LockGuard(Lock&); ~LockGuard(); };
class Condition {
  void acquire(); void release(); bool locked() const noexcept; Lock& mutex() noexcept;
  void wait();                              // Requires the lock; re-acquires before returning
  template <typename Pred> void wait_for(Pred pred);
  void notify(std::size_t n = 1); void notify_all();
};
```

The subtle part: the lock records no owner and is not reentrant — a second `acquire()` from the
same task waits for itself. Hand-off to the queue head happens inside `release()`, so a newcomer
never jumps the queue. `Condition::wait_for`'s predicate runs with the lock held and must not
block.

### `<weave/queue.hpp>` — Queue, PriorityQueue, LifoQueue

```cpp
template <typename T> using Queue = /* FIFO */;          // Queue(std::size_t maxsize = 0)
template <typename T> using LifoQueue = /* LIFO */;
template <typename T> using PriorityQueue = /* min-heap, T: LessThanComparable */;
// On each: put/put_nowait, get/get_nowait, qsize/empty/full/maxsize,
//          task_done, join, shutdown(bool immediate = false)
class QueueEmpty / QueueFull / QueueShutDown : std::runtime_error;
```

The subtle part: `shutdown()` closes puts immediately but lets `get()` drain what is already
queued; `immediate = true` drains and settles the `join()` accounting in one call. `task_done()`
after shutdown stays valid, to settle items already delivered.

### `<weave/semaphore.hpp>` — Semaphore, BoundedSemaphore, guards

```cpp
class Semaphore { explicit Semaphore(std::size_t value = 1); acquire(); release(); locked(); };
class BoundedSemaphore { /* same, but over-release throws std::logic_error */ };
class SemaphoreGuard / BoundedSemaphoreGuard { /* scope = held permit */ };
```

The subtle part: `release()` never suspends and needs no matching `acquire()` (semaphores record
no owner) — except that `BoundedSemaphore` throws once the count would pass the constructor's
bound.

### `<weave/barrier.hpp>` — Barrier

```cpp
class Barrier {
  explicit Barrier(std::size_t parties);    // parties >= 1, else std::invalid_argument
  std::size_t wait();                       // Blocks; returns the arrival index in [0, parties)
  void abort();  void reset();              // Non-suspending
  std::size_t parties() const noexcept;  std::size_t n_waiting() const noexcept;
  bool broken() const noexcept;
};
class BrokenBarrierError : std::runtime_error;
```

The subtle part: there is no `async with barrier` counterpart — call `wait()` explicitly when you
need the index. A cancelled waiter leaves cleanly without breaking the barrier.

### `<weave/sync.hpp>` — combinators

```cpp
template <typename... Ts> void gather(Ts&&... tasks);
std::vector<std::exception_ptr> gather(std::initializer_list<Task>, return_exceptions_t);
void wait_for(const Task& task, duration timeout);
void timeout(std::function<void()> body, duration limit);
WaitResult wait(std::initializer_list<Task>, ReturnWhen = ALL_COMPLETED,
                std::optional<duration> timeout = std::nullopt);
Task shield(Task& inner);
AsCompleted as_completed(std::initializer_list<Task>);   // .pending() / .next()
class TaskGroup { Task create_task(...); void cancel(std::string msg = {}); void wait(); };
struct TimeoutError : std::exception;
class ExceptionGroup : public std::exception { /* exceptions() in completion order */ };
```

The subtle part, per combinator:

- `gather` (default) rethrows the first failure **without** cancelling siblings; cancelling
  siblings on failure is `TaskGroup`'s semantics.
- `wait_for` on timeout (or when its caller is cancelled) cancels the task **and waits for it to
  land** before throwing — nothing keeps running behind your back.
- `shield` protects against combinators that cancel child tasks; a plain `await()` never
  propagates cancellation into the awaited task anyway.
- `TaskGroup::wait()` wraps every child failure — even a single one — in an `ExceptionGroup`.

### `<weave/debug.hpp>` — diagnostics and the last resort

```cpp
namespace debug {
  struct Waiter { int task_id; std::string task_name; int ev_id; duration since; };
  struct OwnerlessWaiter { std::string primitive; int ev_id; duration since; };
  struct Snapshot {
    std::vector<Waiter> waiters;
    std::vector<std::string> pending_tasks;
    std::vector<OwnerlessWaiter> ownerless_waiters;
  };
  Snapshot snapshot();
  std::vector<UnretrievedFailure> take_unretrieved_failures();
  void dump(const char* tag = "weave") noexcept;
}
[[noreturn]] void fatal(std::string_view why) noexcept;
```

The subtle part: nothing in `debug` suspends or mutates, so it is callable from failing tests, done
callbacks and the harness chain. `fatal` is not a query: it ends the run through the backend's
failure channel and never returns — call it only from simulation code, never during static
initialisation or after the run stopped.

### `<weave/sv.hpp>` — cross-language edges

```cpp
namespace sv {
  class Edge {
    explicit Edge(const char* name);
    void fire();  void wait();  bool wait(duration);
    bool bound() const noexcept;   // Testbench claimed the name? (false on SystemC)
  };
}
```

The subtle part: one name is one backend event for the whole run, and nothing is ever destroyed —
creating two `Edge`s from one name gives you one edge, which is the intended way to share it.

### `<weave/test.hpp>` + `<weave/sc.hpp>` — tests and bootstrap

```cpp
WEAVE_TEST(name) { /* body */ }        // Registers name; run serially in name order
int weave::sc::run();                  // SystemC bootstrap, called from sc_main
```

The subtle part: a test body runs as the root task — every rule about task contexts and blocking
points applies inside it.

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
