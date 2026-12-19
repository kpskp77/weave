# Weave backends

A backend is one implementation of the port contract (see [architecture.md](architecture.md)). For the implementation checklist, see [Adding a backend](contributing/backends.md).

## The port contract

`src/core/port.hpp` is the authoritative contract and the only interface `src/core` depends on.
A backend implements every call below:

```cpp
namespace weave::port {
void spawn(int task_id);
void trigger(int ev_id);
int create_event();
void destroy_event(int ev_id);
std::int64_t ticks_per_sec();
std::int64_t now_ticks();
int owner_task();
void set_owner_task(int task_id);
void wait(int ev_id, std::int64_t timeout_ticks, int abort_id, int* status);
[[noreturn]] void fatal(const char* msg);
}  // namespace weave::port

extern "C" void weave_task_main_(int task_id);
```

| Call | Contract |
|---|---|
| `spawn(task_id)` | Creates a simulation process that executes `weave_task_main_(task_id)`. The child runs only after the parent suspends or finishes, consistent with `create_task`. |
| `create_event()` / `trigger(ev_id)` / `destroy_event(ev_id)` | One-shot wakeup. Keep the id returned by `create_event()` and eventually pass it to `destroy_event()`; dropping it leaks a backend event object. Never trigger a destroyed id. |
| `wait(ev_id, timeout_ticks, abort_id, status)` | The single blocking point: a race among the event, timeout and cancellation legs. `ev_id < 0` disables the event leg, `timeout_ticks < 0` the timeout leg, and `abort_id < 0` the cancel leg. `status` reports `0` event hit, `1` timeout, `2` cancelled. Cancellation wins a same-slot tie. A wait with all three legs disabled is rejected; with `abort_id < 0`, `status` never reports `2`. |
| `ticks_per_sec()` / `now_ticks()` | The backend tick base and current time in that same unit. Both are non-suspending. `now_ticks()` must be callable outside a task and must not advance time; the core clamps it monotonically and tolerates a throwing implementation. |
| `owner_task()` / `set_owner_task(task_id)` | Task identity per simulation process, `0` when the process runs no task body. Both are non-suspending, never throw, and `owner_task()` must answer `0` before simulation starts. `set_owner_task()` is called only by `weave_task_main_` around each task body; `0` clears the entry. |
| `fatal(msg)` | Reports a contract violation through the backend's own failure channel and terminates the simulation. `msg` is NUL-terminated and outlives the call. It is the last port call of a run. It never returns and never unwinds into the caller, so the run cannot continue past the violation or be mistaken for a pass. |

Every backend must also preserve the process model these calls assume:

- at any instant at most one process executes weave bookkeeping, and it is never preempted; a task
  body runs to its next blocking point without interference, so bookkeeping between blocking points
  is atomic and needs no `std::mutex` / `std::atomic` / spinlock / `std::thread`;
- suspension is the process handing over the scheduling right;
- state that must outlive a blocking point is consistent and published before entering `wait`;
- `spawn` schedules a child, it never runs it inline;
- an event id is a one-shot wakeup and is destroyed on every wait path;
- `wait` is the only call that may suspend; the queries never suspend.

`weave_task_main_(int task_id)` is implemented by the core, not by the backend. Bootstrap entry
points are outside the port contract; each backend picks its own form (`weave::sc::run()` or
`weave_run`).

## Backend overview

| Macro | Backend | Bootstrap entry | Status |
|---|---|---|---|
| `WEAVE_BACKEND_SVDPI` (default) | SystemVerilog DPI (VCS/IES/Xcelium) | `extern "C" void weave_start_()`, called from the `weave_run` task in sv/weave/run.svh | Verified on VCS |
| `WEAVE_BACKEND_SYSTEMC` | SystemC (xmake-repo 3.0.2) | `int weave::sc::run()`, called from sc_main | Verified on SystemC |

Switching:

```bash
xmake f --backend=systemc && xmake   # default is svdpi
```

Manual builds: just define the corresponding macro; with no macro defined,
`src/core/config.hpp` defaults to SVDPI.

## The SVDPI backend

The DPI boundary (`src/backend/svdpi.cpp` + `sv/weave/dpi.svh`):

- **imports (provided by SV)**: `weave_sv_spawn_` (creates a process via fork...join_none),
  `weave_sv_trigger_` (one-shot wakeup: fires the event and marks the waiters registered on that id),
  `weave_sv_create_event_` / `weave_sv_destroy_event_` (event table), `weave_sv_ticks_per_sec_`,
  `weave_sv_now_ticks_` (current `$time` in ticks — a plain query, no suspension),
  `weave_sv_current_task_` / `weave_sv_set_owner_` (the task identity of the calling process, see
  below), `weave_sv_set_root_done_ev_`, `weave_sv_wait_` (three-legged wait, the only blocking primitive:
  register in the package's waiter registry, suspend on the waiter's own wakeup event
  `if (w_state_[wd] == 0) @(w_evt_[wd])` — a durable flag plus a per-waiter edge, because a
  level-sensitive `wait` on the registry array costs O(N²) on VCS (see the `sv/weave/weave_pkg.sv`
  header); the timeout leg is covered by the persistent timer service, whose deadlines sit in a
  min-heap so "find the earliest" and "drain the expired" are O(log N) each rather than the
  O(armed) two-scan — never `fork … join_any`, see the "Pitfalls" section of
  [../AGENTS.md](https://github.com/kpskp77/weave/blob/main/AGENTS.md)).
- **exports (provided by C++)**: `weave_task_main_` (task dispatch, reachable from SV via
  weave_sv_spawn_), `weave_start_` / `weave_test_status_` (tb bootstrap; the package's `weave_run` task
  calls them), `weave_sv_edge_id_` / `weave_sv_edge_bind_` (a named `sv::Edge` and the testbench's
  `weave_edge` meet on one id, see below). The imports in the opposite direction are made under a
  DPI-scope guard the backend owns — see "Task identity across the DPI boundary" below.

A testbench needs `+incdir+<weave>/sv`. The names a testbench may use
are listed on the [SystemVerilog](api/sv.md) page.

### Cross-language binding

The testbench-facing semantics of `sv::Edge`, `weave_edge` and `weave_notify` belong to the
[SystemVerilog](api/sv.md) page; the backend supplies only their binding and storage:

- `sv::Edge` maps a name to one persistent backend event. A C++ constructor registers an id under
  the name, creating the event if the testbench has not done so; `weave_edge::new` asks for it
  through `weave_sv_edge_id_` and publishes its own through `weave_sv_edge_bind_` when C++ has not
  created one yet. Either creation order works, and `bound()` reports whether the testbench claimed
  the name — always false under SystemC, where an `Edge` is a plain `sc_event`.
- `weave_notify` owns a private event per object, with no C++ handle and no name binding. `close()`
  releases the waiters it finds and then destroys that private id without suspending.

### DPI import boundary

Shared RTTI makes a cross-DSO `catch` match; it does not make the crossing legal. The SVDPI boundary
is the consumer's `import "DPI-C"`, and a `CancelledError` (or `TimeoutError`, or any exception of
the consumer's own) raised while that import's frames are still on the stack leaves through it —
IEEE 1800 §35.9.2 forbids that, and VCS 2018.09 ends the run with
`Error-[DPI-UED] Uncaught C++ Exception detected`. An in-weave blocking point reached under simulator
frames is exactly such a case (see "Out-of-weave blocking" in [architecture](architecture.md)), so a
cancellation there cannot land. The backend cannot convert it: `port::wait` returns normally with
`status = 2`, and the throw happens one frame above it. The consumer owns the guarantee — catch
inside the import and return normally, or keep in-weave blocking points out of imports.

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
// run(): spawns the root task and the stop process → sc_start() until sc_stop(); the core
// prints PASSED/FAILED when the root task lands
// → returns root_status() as the process exit code; if the SystemC on your target platform
// uses C++ linkage, drop extern "C"
```

## Shared library ABI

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
  example targets use neither, and still work in release mode with `-fvisibility=hidden`);
- How to check: the boundary types must stay undefined in the consumer —
  `nm -D <exe> | grep _ZTIN5weave` should show `U` for `CancelledError`, `TimeoutError`,
  `ExceptionGroup` and `BrokenBarrierError`, with their definitions only in `libweave.so`. A
  payload that throws and catches its own `Queue*` exception may show that type's typeinfo as
  `V`, so do not require a blanket "all `U`"; if `what()` is ever moved back to an inline
  definition, definitions of the boundary types reappear and `catch` regresses to mismatch;
- The cost: `CancelledError` thereby becomes a polymorphic type (with a virtual destructor, no
  longer trivially copyable); its invariants reduce to "borrowed view, no heap members, nothrow
  copy" (the `static_assert`s in `task.hpp` watch exactly these three things).

Loading the `weave` and example/test libraries via `-sv_lib` (the VCS scenario) works the same way:
the single copy of RTTI inside the library is shared through the dynamic linker.

**Fatal report across the ABI**: the unrecoverable path (see the "Why contract violations are fatal"
section of [architecture](architecture.md)) never throws, so it has no typeinfo to share. It leaves
through `port::fatal`, which is backend-specific and therefore lives in the backend DSO: SVDPI calls
`weave_sv_fatal_` (declared `export "DPI-C"` in `sv/weave/dpi.svh`, defined in `sv/weave/fatal.svh`,
`$fatal(1, …)` — a function and
not a task, so an SV function can call it too), SystemC calls
`SC_REPORT_FATAL`. Both terminate the process, so no frame of the consumer's ever unwinds — which is
precisely why a consumer cannot make a contract violation disappear.

The public `weave::fatal(why)` — a consumer's own unrecoverable verdict — leaves through the very
same `port::fatal` channel (only the `site` clause is absent), so it is available on both backends
and a portable test needs no backend-specific `$fatal` / `SC_REPORT_FATAL` for it.
