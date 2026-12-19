# Adding a backend

A backend is one implementation of the port contract (see
[the port contract](../backends.md#the-port-contract)).

## Steps

1. Add a macro to `src/core/config.hpp` (including the mutual-exclusion check and default
   logic).
2. Create `src/backend/<name>.cpp`, the whole file guarded by
   `#if defined(WEAVE_BACKEND_<NAME>)`, implementing the 6 `weave::port` primitives, the timer/identity
   queries and writes (`ticks_per_sec` / `now_ticks` / `owner_task` / `set_owner_task`) plus a
   bootstrap entry point of your choice (see svdpi.cpp / systemc.cpp).
3. xmake mapping: add a value to the `--backend` option, compare `get_config` inside the target to
   define the macro and the dependencies.
4. Regression: `just test-all` must be fully green (name any new self-check target `weave_smoke_*` and
   register it in the `test-sc` or `test-vcs` recipe of the `justfile`; `test-all` only chains them).

Core is not touched: a backend is one macro-guarded file plus its bootstrap entry point. If a
change reaches into `src/core/` or the public headers, the port contract is missing a suspension
shape — that is a contract change, not a backend one.

## Task identity across the DPI boundary

`port::owner_task()` — "which task body is this *process* executing, 0 if none" — is the one piece
of state that cannot live in `src/core`: it is per simulation process, while a C++ global is per
process-wide. The two are not the same across a cross-language callback: when a testbench (or the
harness) calls into a C++ export while another task is frozen inside an export window, the C++ stack
belongs to the *caller*, so "the innermost `weave_task_main_` frame" answers the wrong question, and
the backend is the only layer that can tell the two parties apart.

- SVDPI: `int p_owner_ [process]` in `sv/weave/task.svh`, read through
  `weave_sv_current_task_()` (must be `function automatic` — `process::self()` is illegal in a static
  function context) and written through `weave_sv_set_owner_()` (0 deletes the entry, which is how the
  table stays bounded: `weave_task_main_` clears it when the body returns).
- SystemC: the same table keyed by the process object —
  `std::unordered_map<const sc_core::sc_object*, int> g_owner`, read through
  `sc_get_current_process_handle().get_process_object()` (`valid()` is false outside any process,
  i.e. in `sc_main`, which is exactly the ownerless case). Keying by the process, not by a single
  int, is what makes a plain `SC_THREAD` safe: such a thread may call into weave while a task body
  is parked, and it must see *no* identity instead of the parked task's. A scalar plus save/restore
  inside `port::wait` would only have isolated coroutines that suspend *through* the port, and would
  leave the parked task's value behind for anyone else.
- Ownerless wait: `port::wait` accepts `abort_id < 0` (no cancel leg) for exactly the leaf waits
  and synchronization composite waits that may run without a task context (`sleep`,
  `Event`/`Pulse`/`sv::Edge` waits, `gather`, and the `Event`-backed primitives
  `Lock`/`Semaphore`/`Barrier`/`Queue`/`Condition`). SystemC builds the wait without the abort leg;
  SV's `weave_sv_wait_` already handled `abort_id < 0` because the package's own
  `weave_edge::wait_edge` uses that form. The task-lifecycle composite waits (`Task::await`,
  `wait_for`, `timeout`, `wait`, `as_completed::next`, `TaskGroup::wait`) still reject an ownerless
  caller — but through `detail::fatal_report`, not an exception: they need the caller's
  `TaskRecord`, and a throw would unwind through a DPI export.
- Consumption side (SVDPI) — the backend owns the DPI scope: every suspension, and
  `current_task()`, calls back into the package, and the engine resolves such a call through the DPI
  scope of the *calling process*. A consumer's testbench process imports its own package, usually not
  `weave_pkg`, so without help the first of those calls aborts the run on VCS 2018.09 with
  `Error-[DPI-DXFNF] … 'weave_sv_current_task_' … is not defined or visible` (shuttle hit this).
  Making every embedding library know and restore weave's scope would leak a backend detail into each
  consumer, so `src/backend/svdpi.cpp` wraps **every** import in a guard: it caches
  `svGetScopeFromName(WEAVE_SV_PACKAGE)`, switches to it for the call, and restores the caller's
  scope on the way out (the consumer still needs *its* scope for its own exports). A consumer
  therefore needs no `svSetScope` of its own. The macro defaults to `"weave_pkg"` and can be
  overridden with `-DWEAVE_SV_PACKAGE=`; only this C++ side needs it.
