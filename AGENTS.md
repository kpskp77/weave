# AGENTS.md

Constraints for changes in this repository. Rules only: no rationale, no mechanism descriptions, no
file maps — those live in [docs/architecture.md](docs/architecture.md) (design decisions),
[docs/backends.md](docs/backends.md) (backend, ABI), [README](README.md) (positioning), and in the
header comment of the file a rule names.

**Rule = one imperative constraint you can check against a diff.** If a sentence explains *why*, it
belongs in `docs/architecture.md`, not here.

## The premise

Weave is a behaviour orchestration layer between C++ test logic and EDA simulation kernels; its API
is borrowed from asyncio. **A simulation process is a coroutine, not an OS process**: exactly one
runs at a CPU instant, it suspends only at `port::wait`, and it is never preempted. Every guarantee
below follows from that model — when no rule covers your case, derive the answer from the model
instead of guessing.

## Guarantees (every `src/core/` change)

- No `std::mutex`, `std::atomic`, spinlock or `std::thread` in `src/core/`.
- One blocking point only: `detail::backend_wait()` → `port::wait`. Nothing else may suspend.
- Publish before you suspend: a body leaves consistent, published state before entering `port::wait`.
- Never kill a task process.
- Never order anything with a sleep (`#delay`, `sleep(d)`, "let the other side catch up"). Use an
  `Event` or a preceding blocking point.
- Port surface frozen: `spawn`, `create_event`, `trigger`, `destroy_event`, `ticks_per_sec`, `wait`
  (suspending); `now_ticks`, `owner_task` (queries); `set_owner_task` (identity write);
  `weave_task_main_` (dispatch). No DPI/SystemC/thread API in `src/core/`.
- Backend selection is the compile-time macro in `src/core/config.hpp` only. Public headers never
  branch on it.
- A new backend is one macro-guarded `src/backend/*.cpp` plus a bootstrap entry point, with zero
  changes to core.
- Touch the port contract only for a new suspension shape; add a fatal site only for a failure an
  exception cannot carry.

## Build and verify (mandatory after changes)

- After **every** change run both recipes; no cherry-picking, no skipping:

```bash
just test-all     # self-checks: build smoke payloads, run each weave_smoke_* via xmake run, once per backend
just example-all  # example regression, both backends
```

- Cross-backend changes (`port.hpp`, `src/backend/`, `src/core/config.hpp`, xmake macro mapping) need
  both. Example-only changes need `just example-all` alone.
- Single backend by hand: `xmake f --backend=svdpi && xmake run weave_smoke_svdpi_vcs`, then
  `xmake f --backend=systemc && xmake run weave_smoke_sc`, then `xmake f --backend=svdpi`.
- A new self-check target (a `weave_smoke_*` binary, or a `weave_smoke_*` phony target with an
  `on_run` script such as `weave_smoke_svdpi_vcs`) goes into `test-sc` or `test-vcs` in the
  `justfile` (`test-all` only chains them).
- Do not add custom xmake tasks: the build targets live in `xmake.lua`, the recipes in `justfile`.
- `tests/` and `examples/` stay separated: examples link `libweave.so` only via `add_deps("weave")`
  and never inline core sources; no example is compiled into a `weave_smoke_*` payload, and vice
  versa.
- Without VCS, `tests/run-eda.sh` printing SKIP and returning 0 counts as a compile-only pass.

## Definition of done

- `just test-all` and `just example-all` pass (or the narrower recipe this change requires).
- Only the files you changed were formatted (`clang-format` / `verible-verilog-format` / `stylua`).
- A changed public header compiles standalone under C++17, C++20 and C++23 with
  `-Wall -Wextra -Werror`.
- A changed English doc has its Chinese twin updated in the same commit, rewritten from the facts
  and reread standalone under the Chinese prose rules rather than translated sentence by sentence.
- A changed doc passes `just docs-build`, whose dead cross-reference check is the link gate.
- No debug `printf`, no commented-out code, no temporary files left behind.
- All report and diagnostic output goes through `simlog` (`weave.<module>` in core, `weave.test` in
  tests, `weave.example` in examples); never `printf`, `std::cout` or `stderr` writes.

## `src/core/` code rules

### Blocking and cancellation

- Through `backend_wait` you publish `TaskRecord::wait_ev` / `wait_since`; the guard retracts
  `wait_ev` (`wait_since` is the age report and is not cleared).
- `cancel(msg)` arms `cancel_armed`, records the msg, triggers the private abort event. Nothing else.
  `CancelledError(msg)` is injected at the blocking point.
- Cascade cancellation of siblings passes an empty msg; injection and the rethrow at `await` keep the
  original.
- Type hierarchy is frozen: `CancelledError` does not derive from `std::exception`; `TimeoutError`,
  `ExceptionGroup` and `BrokenBarrierError` derive from `std::exception`.
- `what()` and `~BrokenBarrierError` stay out-of-line. `CancelledError` stays polymorphic with a
  virtual destructor.

### Failures that end the run

- Route them through `detail::fatal_report(WEAVE_SITE, what)` → `port::fatal`. Never `throw`, never
  a bare `stderr` write. That covers: a task-lifecycle composite wait with no task context (or,
  defensively, after the body returned), `Task::await()` on itself, `TaskGroup::wait()` from its own
  child, `shield()` on the running task.
- `fatal_report(nullptr, …)` is reserved for the public `weave::fatal`: a consumer's own
  unrecoverable verdict, never a core site.
- Recoverable misuse throws `std::logic_error` before mutating anything: `Lock`/`Semaphore` protocol
  errors, `as_completed`/`TaskGroup` misuse, an invalid handle.
- No catchable type for a contract violation. Do not reintroduce `DeadlockError`.

### Event

- `set()` snapshots the current waiters.
- On both paths (success and cancellation) `wait()` unlinks its wake event from `wake_evs` before
  destroying it, carried by a single `detail::scope_exit`.
- In `wait()` the "clear `waiting` + destroy event" pair is one guard; in `TaskGroup::wait()` only the
  destruction is guarded.

### Lock

- `release()` hands ownership to the queue head inside the same non-suspending call, `held` staying
  true.
- A waiter cancelled after it was `granted` calls `handoff()` to the next one.

### Guards

- `detail::on_scope_exit` guards state that has readers after the frame dies: `Event::wait`,
  `AsCompleted::next`, `wait`, `TaskGroup::wait`, and the ownerless registration in `backend_wait`.
- Guard destructors neither throw nor suspend. Cleanup that must suspend stays in explicit code.

### Time

- int64 femtoseconds. `to_ticks` rounds up; non-positive durations clamp to 0 ticks.
- Out-of-range literals are compile errors. Runtime `+ - * /` overflow and division by zero throw.
  Nothing wraps.
- Simulation time (`now()`) is clamped monotonically non-decreasing.
- `wait_until` returns without suspending for an expired deadline.
- `now()` saturates when a backend reports `ticks_per_sec() == 0`.
- `ticks_per_sec()` is queried once and cached; conversions use `__int128`.

### Failure propagation

- `gather` rethrows the first failure it observes and leaves the siblings running; it cascade-cancels
  them only when gather itself is cancelled.
- `wait_for` timeout: cancel the task, wait for its landing, then throw `TimeoutError`.
- `wait_for` with a cancelled caller: cascade-cancel the awaited task, wait for its landing, then
  rethrow the original `CancelledError` with its msg (the cascade carries none).
- `timeout(body, limit)` = that pair with the body spawned as a task. Do not reimplement it.

## Where new content goes

| Content | Location |
|---|---|
| New public diagnostic header (debug/…) | `include/weave/debug.hpp` + `src/core/debug.cpp` + umbrella include |
| New event-domain primitive (Pulse/…) | `include/weave/event.hpp` + `src/core/event.cpp` |
| New cross-language surface (sv/…) | `include/weave/sv.hpp` + `src/core/sv.cpp` + umbrella include |
| New SV-side public class | `sv/weave/<domain>.svh` (guarded) + its `` `include `` line in `sv/weave/weave_pkg.sv` + a probe in `tests/weave_tb.sv` driven by a `tests/sv_edge_semantics.cpp` case |
| New SV subject (state, helpers, a service) | its own guarded `sv/weave/<domain>.svh` + its `` `include `` line in `sv/weave/weave_pkg.sv` |
| New sync primitive (TaskGroup/shield/as_completed/…) | `include/weave/sync.hpp` + `src/core/sync.cpp` |
| New communication primitive (Queue/Lock/Semaphore/…) | New public header `include/weave/<domain>.hpp` + include it from the umbrella |
| New backend | `src/backend/<name>.cpp` (macro-guarded) + macro in `src/core/config.hpp` + xmake mapping |
| New self-check assertions | `tests/<domain>_semantics.cpp`, used by both `weave_smoke_sc` and `weave_smoke_svdpi` |
| Backend-only assertion body | its own file and target, e.g. `tests/svdpi_scope_semantics.cpp` |
| Self-check on a body that must end the run | `tests/fatal_semantics.cpp` (core violations) or `tests/fatal_user_semantics.cpp` (public `weave::fatal`) → `weave_fatal_*` payloads, judged inverted by `tests/expect_fatal.sh` / `tests/run-eda.sh --expect-fatal` |
| New example | `examples/<domain>_demo.cpp` (globbed, no `xmake.lua` change) |
| New documentation page | `docs/<path>.md` + its twin `docs/zh/<path>.md` + a sidebar entry for both locales in `docs/.vitepress/config.mts` |

- Header layering: time → task/event → sync → test, umbrella `weave.hpp` last.
- Core internal state lives only in `src/core/*_internal.hpp`.

## Naming

- SVDPI has no package-level access control, so the two SV sides are spelled: a testbench-facing
  name has no trailing underscore and no `weave_sv_` prefix (`weave_run`, `weave_edge`,
  `weave_notify`, `weave_ns`, `weave_now`); every other SV identifier — package variable, function,
  task, DPI symbol on either side of the boundary, class member — ends in exactly one and is
  `local` when it is a class member. The C++ declaration of a DPI symbol spells the same suffixed
  name; never a `c_name` mapping.
- A primitive with an asyncio counterpart reuses its name, including the `Error` suffix
  (`CancelledError`, `TimeoutError`, `BrokenBarrierError`). Never a bare state noun. Check asyncio
  first, do not invent.
- Project-specific concepts keep C++ conventions (`duration`, `WEAVE_TEST`, `weave::sc::run()`).
  `detail::` and `g_*` are unconstrained.
- Build as C++17, and keep the public API complete there. Do not require a C++20+ feature.
- Public headers compile standalone under C++17/20/23 with `-Wall -Wextra -Werror`.

## Tests

- One `run_case(__func__, "caseN", [&] { ... })` per case; failure is
  `throw std::logic_error("caseN: description")`; every `WEAVE_TEST` ends with `report(__func__)`.
- Use "the waiting side returned" as the signal that the triggering side passed its blocking point.
- Assertion bodies live in `tests/`, separate from backend entry points, shared by both smoke
  payloads. Tests run serially in name order; any failure fails the run.
- `tests/scope_sc_thread_semantics.cpp` (raw `sc_spawn`, non-task `SC_THREAD`) is linked only into
  `weave_smoke_sc`; `tests/svdpi_scope_semantics.cpp` (`svdpi.h` scope switching) only into
  `weave_smoke_svdpi`.
- A body that must die goes into `tests/fatal_semantics.cpp`, never a smoke payload.
- A task need not be awaited and may outlive its creator; only captured state is constrained. A
  task body must not capture a stack frame that can die before the task lands: capture state by
  value or shared ownership, or join the task with `await`/`gather` before that frame returns.
- A task still pending when the run ends is abandoned without stack unwinding: do not rely on local
  destructors in its frame for deterministic cleanup.
- Examples: no `run_case`, one final log line through `simlog`, event-driven, passing on both
  backends.

## Code style (before committing)

```bash
clang-format -i <changed .cpp/.hpp>                                        # .clang-format
verible-verilog-format --inplace --flagfile=.verible-format <changed .sv>  # .verible-format
stylua <changed .xmake>                                                    # .stylua.toml
```

- Format only the files you changed.
- Do not run verible on `sv/weave/weave_pkg.sv` or the `sv/weave/*.svh` fragments (their `->` statements
  break the parser); keep them manually consistent with the same parameters.

## Docs and commits

- Docs and code comments never cite test case numbers or test files as evidence for a claim: the
  doc states the law, the case's opening comment names the law it pins. A case may be renamed, split,
  merged or deleted without leaving a stale reference behind. Paths to a suite or a runner are
  operational (how to run, where a new case goes), a citation of a case is not — in `README.md`,
  `examples/README.md`, `docs/**/*.md`, `src/`, `include/` and `sv/` alike.
- `docs/` holds the English pages; `docs/zh/` mirrors that tree file for file in Chinese. `README.md`
  and its Chinese twin `README_zh.md` stay at the repository root and are not site pages. Change one
  and update its twin in the same commit, at the mirrored path.
- A docs page carries no language-switch line: the site's locale menu and the `/zh/` path prefix own
  that navigation. Only the two root READMEs link to each other.
- Write a Chinese twin from the facts, not from the English sentences: list the facts first, draft
  the Chinese from that list, then use the English only to check that none was lost. If a
  paragraph translated back to English reproduces the source word order, rewrite it.
- Chinese prose carries one main point per sentence: split stacked clauses, long attributive chains
  (`……的……的……`) and nested conditions into their own sentences. Keep subject and predicate
  adjacent: no long modifier or parenthetical between them, and no long fronted `……时（例如……）`
  clause.
- Prefer active voice (`被` / `由` only when the actor is unknown or irrelevant). Replace
  nominalizations (`对……进行……`, `进行……处理`) and `使得……` / `通过……来……` with a verb where one
  exists.
- Never calque English syntax or word order. Name the Chinese fact and actor directly instead of
  translating English constructions such as "X that use them" (`用到它们的 X`) or "in an owning
  task" (`在拥有它的任务里`).
- Reuse the Chinese term already established in `docs/zh/` for a concept (`有主任务`, `叶子等待`,
  `置位的取消`, …); grep the Chinese tree before coining or reusing a term. Keep identifiers, API
  names and error text verbatim; translate only the prose around them.
- Bad: `批量等待取快照，且永不排除调用者；这是完成屏障，不是 result_all()。`
  Good: `批量等待只等调用时的那份快照，调用者自己也在其中。它只负责等完成，不汇总失败；要读失败，仍从发布句柄上取。`
- Bad: `阻塞点落在仿真器栈帧里时（例如在 import 中发起阻塞调用），这次等待仍有归属……`
  Good: `在 import 中发起 weave 等待时，weave 内阻塞点落在仿真器栈帧里。这次等待仍有归属……`
- Bad: `在拥有它的任务里，等待期间置位的取消会在这次调用处抛 CancelledError。`
  Good: `任务有主时，等待期间置位的取消就在这里以 CancelledError 抛出。`
- Reread each changed Chinese paragraph alone, with the English page closed, and rewrite every
  sentence that still reads as a translation before finishing.
- Code, comments, identifiers, test names and commit messages are English.
- Commits are Conventional Commits: `type(scope): subject`, one line, imperative-ish, no body unless
  a *why* is genuinely non-obvious. Types: `feat`, `fix`, `docs`, `chore`, `refactor`, `test`,
  `build`. Scopes: `core`, `task`, `event`, `sync`, `time`, `test`, `svdpi`, `systemc`, `api`,
  `docs`, `sv`, `build`, `release`.
- One topic per commit. Do not commit unless asked.

## Pitfalls in this environment (already hit)

- A triggered event's state lingers: `backend_wait` destroys and recreates `abort_ev` after injecting
  cancellation, and combinators on raw port events keep a waiting flag so a trigger always has a
  waiter.
- The SV wait is a synchronous registry write in `weave_sv_trigger_` plus
  `if (w_state_[wd] == 0) @(w_evt_[wd])` on the waiter's own event. Never `fork … join_any`, never `@ev`
  on an event-table entry, never a level-sensitive `wait (w_state_[wd] != 0)`.
- Timeouts only via the persistent timer service; deadlines in a min-heap, never a per-wake `foreach`
  scan, never a per-wait `#delay` leg.
- `sc_main` needs C linkage (see `tests/sc_main.cpp`).
- Run payloads only through `xmake run`; it injects the package `LD_LIBRARY_PATH`. Never add
  `add_rpathdirs` / `after_load` to reach a package directory; a shared library pulled in by
  `add_deps` and landing in the same output directory is reached by the payload's own
  `add_rpathdirs("$ORIGIN")`. Never run `./simv` or a payload directly.
- `add_requires` only at top-level scope in `xmake.lua`. For set_values options use
  `get_config(name) == "..."`, not `has_config(name, value)`.
- No `-fvisibility=default` / `-rdynamic`. Verify cross-DSO `catch`: `nm -D <exe> | grep _ZTIN5weave`
  must show `U` for the boundary types (`CancelledError`, `TimeoutError`, `ExceptionGroup`,
  `BrokenBarrierError`); a payload's own thrown-and-caught `Queue*` may be `V`.
- Every DPI import in `src/backend/svdpi.cpp` goes through the scope guard (cached
  `svGetScopeFromName(WEAVE_SV_PACKAGE)`, caller's scope restored). Same for new imports.
- Never let an exception leave an `import "DPI-C"`. An in-weave blocking point reachable under simulator
  frames is not cancellable: catch inside that import and return normally, or replace the wait with
  an `Event` / `sv::Edge` notification. Tests and examples never suspend at a blocking point in an
  import.
- `sv::Edge`: the testbench constructs `weave_edge` before the C++ side fires. A leg that creates its
  edge later must wait until the C++ side is parked in `wait()`, ordered by an event or another edge,
  never by a `#delay` assumption. Never destroy a name-table entry; `bound()` is the only probe.
