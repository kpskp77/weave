`ifndef WEAVE_RUN_SVH
`define WEAVE_RUN_SVH

  // ── the one entry point a testbench calls ───────────────────────────────
  task automatic weave_run(output int status);
    // weave_start_ is the only entrypoint of C++ code, calling inside weave_pkg,
    // so there is no need to switch sv scope in C++
    weave_start_();  // Bootstrap C++: create and spawn the root task
    weave_sv_wait_done_();  // Suspend this process until the root task is terminal
    status = weave_test_status_();
  endtask

`endif  // WEAVE_RUN_SVH
