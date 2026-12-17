# Positioning

Weave focuses on concurrency orchestration and does not cover all of EDA verification.

## What weave does not provide

- **No DUT access**: signal reads and writes, bus drivers and monitors.
- **No UVM component hierarchy**: no components, phases, sequences or configuration database.
- **No transactions or coverage**: those belong to the verification methodology above the kernel.
- **No SystemC TLM modelling**: weave plugs C++ behaviour into a kernel, it does not model at it.
- **No kernel and no OS threads**: no scheduler, no `std::thread`, no coroutine runtime.

Those come from existing tools — SystemVerilog, UVM, cocotb, SystemC — and weave plugs C++ test
behaviour into them behind one uniform interface. The delegation is the point: a small, stable
orchestration surface on one side, the hardware semantics on the other.

## Limits inside the scope

- **No preemption and no process kill.** Cancellation lands only at in-weave blocking points; a task
  stuck in an out-of-weave blocking call stays stuck until it returns. There is no way to tear a running
  task down mid-call.
- **No cancellation under a simulator frame.** An in-weave blocking point reached inside a
  consumer's `import "DPI-C"` (C++ body → SV export → C++ import) cannot deliver a cancellation:
  the throw would cross the DPI boundary, which IEEE 1800 §35.9.2 forbids (VCS reports `DPI-UED`
  and ends the run). Keep in-weave blocking points in pure-C++ frames, or catch inside the import
  and return normally.
- **No deadlock proof.** `debug::snapshot()` shows who is blocked right now and on what; it cannot
  prove a cycle or that no further progress is possible, because who should wake an `Event` is not
  recorded.
- **No coroutine syntax.** The combinators are ordinary blocking calls, not awaitables; nothing
  returns a future, and `gather`'s default form returns nothing.
- **No `async with barrier`.** A guard cannot hand `wait()`'s index back to the body.
- **Simulation time only.** `now()`/`sleep()` speak simulation time; wall-clock time is the
  simulator's business. The duration ceiling is ≈ 2.56 h of simulation time (int64 femtoseconds).
- **Single consumer for `as_completed`.** Concurrent `next()` calls from several tasks are not
  supported.

## For LLM-assisted verification

Weave assumes an LLM is familiar with asyncio patterns, but does not assume it understands hardware
semantics, so the problem is split into two layers: weave provides a **small and stable**
task/event/sync orchestration interface (see the [mapping table](asyncio.md)), while protocols,
models and test constraints are supplied by the user and by dedicated verification components. For
AI-assisted verification, weave offers a simulation control interface better suited to generation
and feedback-driven correction — not a capacity to "understand hardware automatically".
