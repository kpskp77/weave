`ifndef WEAVE_TASK_SVH
`define WEAVE_TASK_SVH

  // ── process → task identity ─────────────────────────────────────────────
  // Which weave task body the calling process is executing (0 = none; task ids start at 1). Per
  // simulation process, which is exactly what a C++-side scalar cannot represent: a slice of a task
  // suspending in *its* process must not disturb the identity of a process that called into C++
  // through a cross-language export, where the C++ stack belongs to the caller (see
  // src/core/port.hpp — owner_task). Entries are written and removed by the core dispatch entry
  // (weave_task_main_ → weave_sv_set_owner_), so no spawning code has to remember to touch it.
  int p_owner_ [process];

  // Task identity of the calling process. Both must be automatic: process::self() is illegal in a
  // static (module/package-scope) function context. A process that runs no task body — a
  // testbench `initial`, a bootstrap callback — has no entry and therefore reports 0.
  function automatic int weave_sv_current_task_();
    process p = process::self();
    if (p_owner_.exists(p)) return p_owner_[p];
    return 0;
  endfunction

  function automatic void weave_sv_set_owner_(input int task_id);
    process p = process::self();
    if (task_id == 0)
      p_owner_.delete(p);
    else
      p_owner_[p] = task_id;
  endfunction

  // A fork...join_none child does not start until the parent blocks — consistent with asyncio
  // create_task's "scheduled, not run immediately" semantics.
  function automatic int weave_sv_spawn_(input int task_id);
    fork
      begin
        automatic int id = task_id;
        weave_task_main_(id);
      end
    join_none
    return 0;
  endfunction

`endif  // WEAVE_TASK_SVH
