# Diagnostics

```cpp
// <weave/debug.hpp>
namespace debug {
  struct Waiter { int task_id; std::string task_name; int ev_id; duration blocked_for; };
  struct OwnerlessWaiter { std::string primitive; int ev_id; duration blocked_for; };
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

## Diagnosing a hang

A deadlock never times out, so the last resort is `weave::debug`: `debug::snapshot()` returns the
task wait graph — which backend event each live task is blocked on, and for how long in
**simulation** time — and `debug::dump(tag)` logs it through simlog (`weave.debug`, info level), one
line per task, plus one line per ownerless wait (a testbench process, `sc_main` or a non-task
`SC_THREAD` parked in an ownerless wait — those carry no task identity, so they get their own list).
Neither suspends nor changes state, so both are callable from a done callback or the harness chain,
and the dump shares the core trace's stream, sim-time stamp and `SIMLOG_LEVEL` switch
(`SIMLOG_LEVEL="weave*=debug"` for the lifecycle trace). A snapshot describes a hang; it does not
prove a cycle (any party may `set()` an `Event`, so "who should wake this" is not recorded
anywhere). See [architecture](../architecture.md#deadlock-diagnostics-only-the-edges-the-core-can-see).

## Ending a run on purpose

When the snapshot settles the question — or when a test's own retry loop cannot converge — end the
run with `weave::fatal(why)`. It takes the same path as the core's own violations: the
`weave: fatal: <why> (task N '<name>')` headline through simlog, the wait-graph dump, the flush, and
the backend's failure channel. Prefer it to the alternatives: a `throw` can be caught above the call
site (or inside a combinator) and leaves a run that merely looks slow — and then green, since no
task ever reaches FAILED; `std::abort()` skips the flush and never reaches the simulator's
transcript; and `$fatal` / `SC_REPORT_FATAL` are backend-specific, so portable test code cannot use
them without `#ifdef`.
