# Tasks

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

Success looks like: the run prints `WEAVE TEST PASSED` when the root task lands. Under SystemC the
entry point is
`int sc_main(int, char**) { return weave::sc::run(); }`; under SVDPI your testbench compiles
`sv/weave/weave_pkg.sv` and calls `weave_run(status)`.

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
// SV side (sv/weave/edge.svh)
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

A wait handle that a transient object owns needs the other shape: a SystemVerilog-only, per-object
notification instead of a shared name. `weave_notify` has native SystemVerilog `event` wait
semantics (nothing is latched) and adds a timeout; it has no C++ binding.

```systemverilog
weave_notify p = new();          // SystemVerilog-only private event; nothing is shared by name
p.notify();                      // Wakes the waiters present right now
p.wait_notify();                 // Returns on a notify or a close
p.wait_notify_for(weave_ns(10), hit);  // hit = a notify landed inside the bound
p.close();                       // Release the waiters, then destroy the event; never suspends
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
snapshot is a picture of blocked waits, not a deadlock verdict: it records which backend event each
waiter is parked on, never who will wake it — so it shows where a run is stuck without proving the
stuckness is circular or permanent.
