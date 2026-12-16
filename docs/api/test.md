# Test registration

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

`WEAVE_TEST(name)` expands to a forward declaration, a file-scope `static const bool` whose
initialiser performs the registration, and the function definition that follows. It must appear at
namespace scope, not inside a function or class. The body is an ordinary function body, but it runs
**inside a task**: blocking primitives, `create_task`, `await` and cancellation all work there.
`register_test` is public so a custom harness can register functions without the macro; its return
value exists only to give the static initialiser something to initialise and is always `true`.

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

Because tests are joined, a task created and not awaited inside a test may outlive that test and
land during the next one. That is legal; its failure will be reported by the unretrieved-failure
warning (see below), not by the test that created it. Design tests so every child is awaited or
drained.

After every test the root sweeps unretrieved failures and logs a `[WARN]` line for each FAILED
task whose exception nobody retrieved:

```text
[           0 ps][weave.registry][warning] [WARN] task 7 'worker': exception was never retrieved: boom
```

All report lines go through `simlog`: `[PASS]`/`[FAIL]` and the suite's summary use `weave.test`,
while `[WARN]` and the run headline use `weave.registry`. `SIMLOG_LEVEL` therefore controls them
like every other diagnostic.

Like asyncio's warning, this does **not** fail the run. It names the task and prints `what()`; a
task that fails and is never awaited shows up exactly once, between the `[PASS]`/`[FAIL]` lines of
the test that created it and the next test's output.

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

## `weave::sc::run()`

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

`sc_main` must have C linkage. The SVDPI side has no `main`: its bootstrap is
reached from the package's `weave_run` task, and both paths run the same registry.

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
| A child task fails unretrieved | `[WARN]` line; run still passes |
| Duplicate `WEAVE_TEST` name | later registration ignored; first body runs |
| No tests registered | bootstrap returns `-1` |

## Related

- [Task](task.md) — the lifecycle a test body runs in.
- [Debug](debug.md) — the [unretrieved-failure warning](debug.md#unretrieved-failure-warnings) behind `[WARN]`.
- [SystemVerilog API](./sv.md) — the `weave_run` bootstrap on the SVDPI side.
