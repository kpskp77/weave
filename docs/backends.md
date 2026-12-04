# Weave backends

A backend is an implementation of the port contract (see [architecture.md](architecture.md)). This
document is for people who need to switch, integrate, or add a backend.

## Backend overview

| Macro | Backend | Bootstrap entry | Status |
|---|---|---|---|
| `WEAVE_BACKEND_SVDPI` (default) | SystemVerilog DPI (VCS/IES/Xcelium) | `extern "C" void weave_start_()`, called from the `weave_run` task in sv/weave_run.svh | Verified on a real VCS kernel (weave_smoke_svdpi_vcs; auto-SKIPs without VCS) |
| `WEAVE_BACKEND_SYSTEMC` | SystemC (xmake-repo 3.0.2) | `int weave::sc::run()`, called from sc_main | Verified on a real kernel (weave_smoke_sc) |

Switching:

```bash
xmake f --backend=systemc && xmake   # default is svdpi
```

Manual builds: just define the corresponding macro; with no macro defined,
`src/core/config.hpp` defaults to SVDPI.

## The SVDPI backend

The DPI boundary (`src/backend/svdpi.cpp` + `sv/weave_dpi.svh`, the fragment of `sv/weave_pkg.sv`
that holds every import and export):

- **imports (provided by SV)**: `weave_sv_spawn_` (creates a process via fork...join_none),
  `weave_sv_trigger_` (one-shot wakeup: fires the event and marks the waiters registered on that id),
  `weave_sv_create_event_` / `weave_sv_destroy_event_` (event table), `weave_sv_ticks_per_sec_`,
  `weave_sv_now_ticks_` (current `$time` in ticks — a plain query, no suspension),
  `weave_sv_current_task_` / `weave_sv_set_owner_` (the task identity of the calling process, see
  below), `weave_sv_set_root_done_ev_`, `weave_sv_wait_` (three-legged wait, the only blocking primitive:
  register in the package's waiter registry, suspend on the waiter's own wakeup event
  `if (w_state_[wd] == 0) @(w_evt_[wd])` — a durable flag plus a per-waiter edge, because a
  level-sensitive `wait` on the registry array costs O(N²) on VCS (see the `sv/weave_pkg.sv`
  header); the timeout leg is covered by the persistent timer service, whose deadlines sit in a
  min-heap so "find the earliest" and "drain the expired" are O(log N) each rather than the
  O(armed) two-scan — never `fork … join_any`, see the "Pitfalls" section of
  [../AGENTS.md](../AGENTS.md)).
- **exports (provided by C++)**: `weave_task_main_` (task dispatch, reachable from SV via
  weave_sv_spawn_), `weave_start_` / `weave_test_status_` (tb bootstrap; the package's `weave_run` task
  calls them), `weave_sv_edge_id_` / `weave_sv_edge_bind_` (a named `sv::Edge` and the testbench's
  `weave_edge` meet on one id, see below). The imports in the opposite direction are made under a
  DPI-scope guard the backend owns — see "Task identity across the DPI boundary" below.

### The SV surface: one package, ten fragments

`sv/weave_pkg.sv` is an aggregator — package header, include list, nothing else. Each subject lives
in its own guarded fragment next to it:

| Fragment | Contents |
|---|---|
| `sv/weave_dpi.svh` | every import and export, i.e. the whole symbol table of the boundary |
| `sv/weave_task.svh` | process → task identity, `weave_sv_spawn_` |
| `sv/weave_event.svh` | event table, waiter registry, trigger / create / destroy |
| `sv/weave_time.svh` | femtosecond durations, fs↔tick conversion, the clock |
| `sv/weave_timer.svh` | deadline heap and the persistent timer service (the only `#delay`) |
| `sv/weave_wait.svh` | `weave_sv_wait_`, the only blocking primitive, and the root-done chain |
| `sv/weave_fatal.svh` | `weave_sv_fatal_`, the report that ends a run |
| `sv/weave_run.svh` | `weave_run`, the one entry point a testbench calls |
| `sv/weave_edge.svh` | `class weave_edge` |
| `sv/weave_pulse.svh` | `class weave_pulse` |

A testbench needs `+incdir+<weave>/sv` (both recipe runners pass it).

Public and private are spelled by the name: everything a testbench may use has no trailing
underscore — `weave_run`, `weave_edge`, `weave_pulse`, `weave_s`/`weave_ms`/`weave_us`/`weave_ns`/
`weave_ps`/`weave_fs`, `weave_sv_now_fs()` — and everything else ends in one, package variables and
functions as well as the DPI symbols, which carry the same suffix in `src/backend/svdpi.cpp`. A
class member is additionally `local`: `weave_edge::name_`/`id_`, `weave_pulse`'s whole state. What
that buys is that the boundary has one spelling and no `c_name` mapping: the C++ declaration and
the SV import are the same word, so a mismatch is a link error rather than a silently unresolved
import.

### Named edges shared with SystemVerilog

A `weave::Event` allocates a fresh wake event per waiter (that is what makes it safe for many
waiters), so it has no stable id to show a testbench. `weave::sv::Edge` (include/weave/sv.hpp) is
the stable-id counterpart: one name is one backend event for the whole run, and both languages fire
and wait on it with `Pulse` semantics — nothing is latched, so a fire nobody waits for is lost,
which is exactly what `->e` / `@e` do on a SystemVerilog `event`.

| C++ | SystemVerilog (`class weave_edge`) |
|---|---|
| `sv::Edge e{"clk"}` | `weave_edge e = new("clk")` |
| `e.name()` | `e.name()` |
| — | `e.valid()` (the registration answered an id) |
| `e.fire()` | `e.fire()` |
| `e.wait()` | `e.wait_edge()` |
| `e.wait(10_ns)` → `bool` | `e.wait_edge_for(weave_ns(10), hit)` |

The bound exists on both sides because the need does: an ownerless waiter has no `Task` handle to
cancel through, so a deadline is the only way out of a wait nobody fires, and a testbench process is
the archetypal ownerless caller. Both forms answer the same two ways — released, or the bound ran
out first — and both answer a non-positive bound without suspending, since an edge latches nothing.

A bound is a duration on both sides, and SystemVerilog has to be told the unit another way: a
`time` argument crosses a scope boundary as a bare integer in the *caller's* timeunit —
SystemVerilog converts nothing, so a `10ns` literal written in a module with `timeunit 1ns` arrives
in the 1 ps package as `10`, a thousand times short (verified on VCS). The SV surface therefore
speaks the same unit as the C++ `duration` — a signed int64 count of femtoseconds — and `weave_ns` /
`weave_us` / `weave_ms` / `weave_s` build one from any scope: `10_ns` on the C++ side is
`weave_ns(10)` here. The two units meet in exactly one place: `weave_sv_to_ticks_` (round up, a
non-positive duration → 0 ticks) and `weave_sv_from_ticks_` (saturate at the int64 ends), which mirror
`detail::to_ticks` / `detail::from_ticks`. `weave_sv_now_fs()` reports the clock in the same unit, so
`weave_sv_now_fs() + weave_ns(10)` is a deadline and a difference of two is a duration. Everything
below the DPI boundary — the `weave_sv_*` imports, the timer service — still counts ticks, and an
out-of-range duration ends the run instead of wrapping, the verdict an out-of-range C++ literal gets
at compile time.

Only one direction of id exchange is cheap — a testbench cannot read a C++ variable, and C++ holds
no symbol for a testbench function — so the *name* carries the binding and the id follows: a C++
`sv::Edge` constructor registers an id under its name, creating one only when C++ is the first side;
`weave_edge::new` asks for it by name (`weave_sv_edge_id_`) and publishes its own only when C++ has
not created one yet (`weave_sv_edge_bind_`).
Either creation order therefore works, and `bound()` reports whether the testbench has claimed the
name — always false under the SystemC backend, where an `Edge` is a plain `sc_event`, which is how a
backend-agnostic payload decides whether to take its cross-language branch (cases1 and 4 in
tests/sv_edge_semantics.cpp, driven by tests/weave_tb.sv). Nothing is destroyed: the lifetime is the
run's, so the "no waiter may outlive its event" rule of the raw primitive does not apply here.

### A pulse the caller owns

`weave_edge` is one event per *name*: shared by everyone who names it, alive for the run, never
destroyed. A transient object — one wait handle per request, per call, per connection — needs the
opposite: an event of its own that dies with it. `class weave_pulse` (sv/weave_pulse.svh) is the
SystemVerilog twin of `weave::Pulse` for that case; C++ already had both halves (the primitive and
the named binder), SV had only the binder.

| C++ (`weave::Pulse`) | SystemVerilog (`class weave_pulse`) |
|---|---|
| `Pulse p;` | `weave_pulse p = new()` |
| `p.fire()` | `p.fire()` |
| `p.wait()` | `p.wait_pulse()` |
| `p.wait(10_ns)` → `bool` | `p.wait_pulse_for(weave_ns(10), hit)` |
| `p.generation()` | `p.generation()` |
| — (the handle's last reference) | `p.close()` — release the waiters, then destroy the event, without suspending |

Same semantics as `Pulse`, including the negative half: nothing is latched, so a fire with no waiter
is lost and a waiter that started after a fire never sees it — `generation()` is how a caller
reconciles the edge it missed. `hit` is decided by the fire count rather than by the wait status,
because the status leg observes the time-slot sticky flag, which cannot tell a fire older than the
wait from a fresh one. A fire *or* a close releases the wait, and both count as a hit; the count
moves only on a fire, so `generation()` means the fire count here too, and a close is what
`is_closed()` reports.

`close()` is the reason the class exists: it releases the waiters it finds, then destroys the id it
owned, so a per-object event does not accumulate for the run's lifetime. The order still matters —
an id must never disappear under a registered waiter (port guarantee 3) — but `waiters_ == 0` is
exactly "nobody is registered", so the last waiter out returns the id in the same non-suspending
step that retracts its registration. `close()` therefore never suspends: it is a `function`, callable
from a `final` block or any other context that must not block, and a teardown path cannot park on a
waiter that never gets scheduled. A closed pulse answers a late wait without suspending, and a late
`fire()` is a no-op rather than a write to a destroyed id.

How to run it by hand (for manual debugging; `just example-all` / `just test-all` perform the same
steps automatically):

```bash
vcs -full64 -sverilog -LDFLAGS "-Wl,--export-dynamic" \
    +incdir+sv sv/weave_pkg.sv tests/weave_tb.sv
# the payload links libweave.so, so the loader needs the build directory
LD_LIBRARY_PATH=build/linux/x86_64/release ./simv -sv_root build/linux/x86_64/release \
    -sv_lib libweave -sv_lib libweave_examples_svdpi
# expected output: "WEAVE TEST PASSED"
```

Automated regression: `tests/run-eda.sh` is the only VCS runner (a bash script in the simlog
arrangement), executed by four phony xmake targets that differ only in payload and judgement:

| Target | `-sv_lib` payload | Contents | Entry |
|---|---|---|---|
| `weave_smoke_svdpi_vcs` | `libweave_smoke_svdpi` | `tests/` assertion bodies | `just test-all` |
| `weave_smoke_fatal_svdpi_vcs` | `libweave_fatal_svdpi` | a core contract violation (inverted judgement) | `just test-all` |
| `weave_smoke_fatal_user_svdpi_vcs` | `libweave_fatal_user_svdpi` | a caller's `weave::fatal` verdict (inverted) | `just test-all` |
| `weave_examples_svdpi_vcs` | `libweave_examples_svdpi` | `examples/` programs | `just example-all` |

Being phony, the targets carry no link step, so each declares its payload as a normal
`add_deps` (unlike the former C++ driver binary, which could not link the payload because of its
undefined DPI symbols). The script locates vcs (`VCS_HOME`/`PATH`), compiles `sv/weave_pkg.sv` (which pulls in its fragments) plus
`tests/weave_tb.sv`, runs simv with the payload, and judges Pass by the output marker
`WEAVE TEST PASSED`; when vcs cannot be found it prints
`[svdpi-test] skipped: no vcs on PATH` and exits with 0 (it probes `vcs` only, not IES).

## The SystemC backend

`src/backend/systemc.cpp` maps the port onto SystemC primitives:

- `spawn` → an `sc_spawn` dynamic process (the child runs only after the parent suspends, consistent
  with fork...join_none semantics)
- events → `sc_event`; the three-legged `wait` → `sc_event_or_list` + kernel timed wait
- time → `sc_get_time_resolution` determines the fs→tick conversion

Integration (the test side supplies sc_main) — note that xmake-repo's SystemC looks for `sc_main`
with **C linkage**:

```cpp
#include <weave/weave.hpp>
extern "C" int sc_main(int, char**);
extern "C" int sc_main(int, char**) { return weave::sc::run(); }
// run(): spawns the root task and the reporting process → sc_start() until sc_stop()
// → returns root_status() as the process exit code; if the SystemC on your target platform
// uses C++ linkage, drop extern "C"
```

**ABI notes (exception types across DSOs)**: `CancelledError` / `TimeoutError` are
thrown by the library and caught by user code. On Linux/Android, libc++abi follows the Itanium ABI and assumes type
information is globally unique (`type_info` is compared by pointer), so both sides must share **the
same** typeinfo object. Writing inline definitions directly in a public header makes GCC/Clang treat
them as vague linkage: every TU that uses the type emits a weak definition; and since, for instance,
xmake `mode.release` sets `symbols = hidden` by default on all non-shared targets
(`-fvisibility=hidden -fvisibility-inlines-hidden`), the copy inside the consumer executable becomes
a **local symbol** — different from the library's copy, so every `catch` silently misses (no error at
link or start-up; the exception just flies out to the outermost level).

The fix lives in the **type definitions**, not in build flags: `what()` for both types is **declared
only in the public header and defined out-of-line in the library** (`src/core/sync.cpp` /
`src/core/task.cpp`). An out-of-line, non-inline virtual function acts as the **key function**, so the
vtable and typeinfo are emitted exactly once, in that library TU; consumer TUs keep only undefined
references that the dynamic linker resolves to that same copy at load time. Consequently:

- Consumers need **no** `-fvisibility=default` and **no** `-rdynamic` (the repository's
  `weave_examples_sc` target has neither, and it still works in release mode with
  `-fvisibility=hidden`);
- How to check: the boundary types must stay undefined in the consumer —
  `nm -D <exe> | grep _ZTIN5weave` should show `U` for `CancelledError`, `TimeoutError`,
  `ExceptionGroup` and `BrokenBarrierError`, with their definitions only in `libweave.so`. A
  payload that throws and catches its own `Queue*` exception may show that type's typeinfo as
  `V`, so do not require a blanket "all `U`"; if `what()` is ever moved back to an inline
  definition, definitions of the boundary types reappear and `catch` regresses to mismatch;
- The cost: `CancelledError` thereby becomes a polymorphic type (with a virtual destructor, no
  longer trivially copyable); its invariants reduce to "borrowed view, no heap members, nothrow
  copy" (the `static_assert`s in `task.hpp` watch exactly these three things).

**Fatal report across the ABI**: the unrecoverable path (see the "Why contract violations are fatal"
section of [architecture](architecture.md)) never throws, so it has no typeinfo to share. It leaves
through `port::fatal`, which is backend-specific and therefore lives in the backend DSO: SVDPI calls
`weave_sv_fatal_` (declared `export "DPI-C"` in `sv/weave_dpi.svh`, defined in `sv/weave_fatal.svh`,
`$fatal(1, …)` — a function and
not a task, so an SV function can call it too), SystemC calls
`SC_REPORT_FATAL`. Both terminate the process, so no frame of the consumer's ever unwinds — which is
precisely why a consumer cannot make a contract violation disappear.

The public `weave::fatal(why)` — a consumer's own unrecoverable verdict — leaves through the very
same `port::fatal` channel (only the `site` clause is absent), so it is available on both backends
and a portable test needs no backend-specific `$fatal` / `SC_REPORT_FATAL` for it.

Loading the `weave` and example/test libraries via `-sv_lib` (the VCS scenario) works the same way:
the single copy of RTTI inside the library is shared through the dynamic linker.

**Exceptions never cross an import.** The shared RTTI above makes a cross-DSO `catch` match; it
does not make the crossing legal. The SVDPI boundary is the consumer's `import "DPI-C"`, and a
`CancelledError` (or `TimeoutError`, or any exception of the consumer's own) raised while that
import's frames are still on the stack leaves through it — IEEE 1800 §35.9.2 forbids that, and VCS
2018.09 ends the run with `Error-[DPI-UED] Uncaught C++ Exception detected`. A weave blocking point
reached under simulator frames is exactly such a case (see "Suspension outside weave" in
[architecture](architecture.md)), so a cancellation there cannot land. The backend cannot convert
it: `port::wait` returns normally with `status = 2`, and the throw happens one frame above it. The
consumer owns the guarantee — catch inside the import and return normally, or keep the blocking
points out of imports.

### Task identity across the DPI boundary

`port::owner_task()` — "which task body is this *process* executing, 0 if none" — is the one piece
of state that cannot live in `src/core`: it is per simulation process, while a C++ global is per
process-wide. The two are not the same across a cross-language callback: when a testbench (or the
harness) calls into a C++ export while another task is frozen inside an export window, the C++ stack
belongs to the *caller*, so "the innermost `weave_task_main_` frame" answers the wrong question, and
the backend is the only layer that can tell the two parties apart.

- SVDPI: `int p_owner_ [process]` in `sv/weave_task.svh`, read through
  `weave_sv_current_task_()` (must be `function automatic` — `process::self()` is illegal in a static
  function context) and written through `weave_sv_set_owner_()` (0 deletes the entry, which is how the
  table stays bounded: `weave_task_main_` clears it when the body returns).
- SystemC: the same table keyed by the process object —
  `std::unordered_map<const sc_core::sc_object*, int> g_owner`, read through
  `sc_get_current_process_handle().get_process_object()` (`valid()` is false outside any process,
  i.e. in `sc_main`, which is exactly the ownerless case). Keying by the process, not by a single
  int, is what makes a plain `SC_THREAD` safe: such a thread may call into weave while a task body
  is parked, and it must see *no* identity instead of the parked task's (tests/
  scope_sc_thread_semantics.cpp pins this). A scalar plus save/restore inside `port::wait` would only
  have isolated coroutines that suspend *through* the port, and would leave the parked task's value
  behind for anyone else.
- Ownerless suspension: `port::wait` accepts `abort_id < 0` (no cancel leg) for exactly the
  event-based waits that may run outside a task body (`sleep`, `Event`/`Pulse`/`sv::Edge` waits,
  `gather`, and the `Event`-backed primitives `Lock`/`Semaphore`/`Barrier`/`Queue`/`Condition`).
  SystemC builds the wait without the abort leg; SV's `weave_sv_wait_` already handled
  `abort_id < 0` because the package's own `weave_edge::wait_edge` uses that form. The
  task-lifecycle operations (`Task::await`, `wait_for`, `timeout`, `wait`, `as_completed::next`,
  `TaskGroup::wait`) still reject an ownerless caller — but through `detail::fatal_report`, not an
  exception: they need the caller's `TaskRecord`, and a throw would unwind through a DPI export.
- Consumption side (SVDPI) — the backend owns the DPI scope: every suspension, and
  `current_task()`, calls back into the package, and the engine resolves such a call through the DPI
  scope of the *calling process*. A consumer's testbench process imports its own package, usually not
  `weave_pkg`, so without help the first of those calls aborts the run on VCS 2018.09 with
  `Error-[DPI-DXFNF] … 'weave_sv_current_task_' … is not defined or visible` (shuttle hit this).
  Making every embedding library know and restore weave's scope would leak a backend detail into each
  consumer, so `src/backend/svdpi.cpp` wraps **every** import in a guard: it caches
  `svGetScopeFromName("weave_pkg")`, switches to it for the call, and restores the caller's scope on
  the way out (the consumer still needs *its* scope for its own exports). A consumer therefore needs
  no `svSetScope` of its own; `tests/svdpi_scope_semantics.cpp` pins this from a module that imports
  nothing, and the guard's restore half from the scope it observes afterwards.

## Adding a backend

1. Add a macro to `src/core/config.hpp` (including the mutual-exclusion check and default
   logic).
2. Create `src/backend/<name>.cpp`, the whole file guarded by
   `#if defined(WEAVE_BACKEND_<NAME>)`, implementing the 6 `weave::port` primitives, the timer/identity
   queries and writes (`ticks_per_sec` / `now_ticks` / `owner_task` / `set_owner_task`) plus a
   bootstrap entry point of your choice (see svdpi.cpp / systemc.cpp).
3. xmake mapping: add a value to the `--backend` option, compare `get_config` inside the target to
   define the macro and the dependencies.
4. Regression: `just test-all` must be fully green (name any new self-check target `weave_smoke_*` and
   add it to the `test-all` recipe in the `justfile`).
