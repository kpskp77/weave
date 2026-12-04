`ifndef WEAVE_FATAL_SVH
`define WEAVE_FATAL_SVH

  // ── the report that ends a run ──────────────────────────────────────────
  // Fatal report (src/core/port.hpp, guarantee 5): the core has detected a violation it cannot
  // continue from — a diagnosed wait cycle, a suspension with no task to suspend. $fatal ends the
  // simulation immediately with a non-zero status and the message below, so the violation stays a
  // failure of the run even though the C++ caller must not receive it as an exception. A function,
  // not a task: $fatal consumes no time, so it is legal in a function body, and a testbench helper
  // that is itself a function can only reach a function — a function may not call a task.
  function automatic void weave_sv_fatal_(input string msg);
    $fatal(1, "%s", msg);
  endfunction

`endif  // WEAVE_FATAL_SVH
