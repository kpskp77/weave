# Tests

**Header:** `<weave/test.hpp>`

`WEAVE_TEST` registers a C++ function as a test. The backend bootstrap runs every registered test
serially inside one root task; a failing test fails the run. There is no test framework, no
fixtures, and no CLI selection — a test is a coroutine body plus an exception.

## At a glance

| Symbol | Purpose |
|---|---|
| `WEAVE_TEST(name)` | declare and register one test function |
| `register_test(name, fn)` | the registration function the macro calls |
| `test_fn` | `void (*)()` — the test body type |

## Declaration

```cpp
namespace weave {

using test_fn = void (*)();
bool register_test(std::string name, test_fn fn);

}  // namespace weave

#define WEAVE_TEST(name) \
  static void name(); \
  static const bool name##_weave_registered_ = ::weave::register_test(#name, &name); \
  static void name()
```

`WEAVE_TEST(name)` expands to a forward declaration, a static initializer that registers the test,
and the function definition that follows. It must appear at namespace scope, not inside a function
or class. The body is an ordinary function body, but it runs **inside a task**: blocking
primitives, `create_task`, `await` and cancellation all work there. `register_test` is public so a
custom harness can register functions without the macro; it always returns `true`.

Test names are the map keys. Duplicate names collapse: the first registration wins and the later one
is ignored, without a diagnostic. Keep names unique — two `WEAVE_TEST(foo)` definitions in one
binary silently produce one test.

## Execution model

The backend bootstrap creates a root task named `"weave_root"` and, inside it, one child task per
registered test, awaited one after another:

- tests run **serially**, in ascending name order (the registry is a `std::map`);
- a test starts at the current simulation time and runs until it blocks; nothing is preempted, and
  the test's task is joined before the next test starts;
- a test that returns is `DONE`; a test that throws is `FAILED`; a test that is cancelled is
  `CANCELLED`;
- a `FAILED` or `CANCELLED` test fails the whole run — the root task never completes normally.

Only the test's own task is joined; child tasks it created and never awaited are not cancelled or
joined. A child may therefore still be running after its test task has returned, and may reach its
terminal state while a later test is running. That is legal; its failure is reported by the
unretrieved-failure warning (see below), not by the test that created it. With only one test there
is no later test: a child that lands before `weave_root` completes is still seen by the final
warning sweep, while a child still pending when the run ends never lands. Awaiting every child is
not required: a task may outlive its creator and remain pending until the run ends. It must own or
share the state it touches; a child still pending at run end does not unwind its frame, so its
local destructors do not run.

After every test the root sweeps unretrieved failures and logs a warning for each FAILED
task whose exception nobody retrieved:

```text
[           0 ps][weave.registry][warning] task 7 'worker': exception was never retrieved: boom
```

All report lines go through `simlog`: `[PASS]`/`[FAIL]` and the suite's summary use `weave.test`,
while the unretrieved-failure warning and the run headline use `weave.registry`. `SIMLOG_LEVEL`
therefore controls them like every other diagnostic.

The warning is diagnostic only: unlike a test's own `[FAIL]` result, it does **not** fail the run.
Like asyncio's warning, it names the task and prints `what()`; a task that fails and is never
awaited shows up exactly once, between the `[PASS]`/`[FAIL]` lines of the test that created it and
the next test's output.

## Return codes

The bootstrap returns the root task's terminal state:

| Root state | Process exit |
|---|---|
| `DONE` | `0` |
| `FAILED` | `1` |
| `CANCELLED` | `2` |
| root not finished | `-1` |

An empty registry makes the bootstrap return `-1` as well: a run with no tests is not a pass.

## Example

```cpp
#include <stdexcept>

#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(my_first_test) {
  Event ready;

  Task waiter = create_task("waiter", [&] {
    ready.wait();
  });

  ready.set();
  waiter.await();

  if (!waiter.done()) throw std::logic_error("my_first_test: waiter did not finish");
}
```

The test body is a task context, so `create_task`, `Event::wait` and `Task::await` are all legal.
A failure is a thrown exception; there is no assertion macro to learn.

## Backend bootstrap

Both backends drive the same test registry and return the root task's status. Call the backend's
entry point from the harness:

### `weave::sc::run()`

```cpp
// <weave/sc.hpp>
namespace weave::sc {
int run();
}
```

The SystemC bootstrap: it creates the root task, runs the registered tests, drives the simulation
until the run stops, and returns the root status (`0` passed, `1` failed, `2` cancelled). Call it
from `sc_main` and return its value:

```cpp
int sc_main(int, char**) { return weave::sc::run(); }
```

`sc_main` must have C linkage.

### `weave_run`

The SVDPI bootstrap. A testbench imports `weave_pkg` and calls it from an `initial` process; there
is no `main` on this side:

```systemverilog
task automatic weave_run(output int status);
```

It bootstraps C++ — creating and spawning the root task that runs the registered tests — then
suspends the testbench process until that root task is terminal and hands back its landing status:
`0` passed, `1` failed, `2` cancelled. The testbench only checks `status`:

```systemverilog
initial begin
  automatic int status;
  weave_run(status);
  if (status != 0) $fatal(1);
end
```

It is the only wait on this side with nothing to bound it: it ends when the run does.

## Running tests

Tests are run by the backend bootstrap, not by `main`:

```bash
# SystemC backend
xmake f --backend=systemc
xmake run weave_smoke_sc

# SVDPI backend (needs a simulator; VCS is the supported one)
xmake f --backend=svdpi
xmake run weave_smoke_svdpi_vcs
```

The protocol-level outcome is the process exit code above; the `[PASS]`/`[FAIL]` lines are logged
by the suite's own cases, not by `WEAVE_TEST` itself. The run's headline — `WEAVE TEST PASSED`, or
`WEAVE TEST FAILED (status=N)` carrying the root status — is logged by the library through `simlog`
when the root task lands, identically on both backends.

## Failures

| Situation | Result |
|---|---|
| A test throws | that test `FAILED`; run exits `1` |
| A test is cancelled | that test `CANCELLED`; run exits `2` |
| A child task fails unretrieved | warning line; run still passes |
| Duplicate `WEAVE_TEST` name | later registration ignored; first body runs |
| No tests registered | bootstrap returns `-1` |

## Related

- [Task](task.md) — the lifecycle a test body runs in.
- [Debug](debug.md) — the [unretrieved-failure warning](debug.md#unretrieved-failure-warnings).
- [SystemVerilog API](./sv.md) — cross-language edges, notifications, and time helpers.
