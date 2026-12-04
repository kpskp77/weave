`ifndef WEAVE_DPI_SVH
`define WEAVE_DPI_SVH

  // ── DPI symbol table ────────────────────────────────────────────────────────────────────────────
  // The whole C++↔SV surface, in one place.
  //
  // context where the C++ entry reaches a task: the body may touch the simulation (weave_task_main)
  // or be called from a process whose DPI scope is the consumer's package (weave_start), and the
  // backend fixes the scope around every call it makes in the other direction.

  // SV → C++
  import "DPI-C" context function void weave_start();
  import "DPI-C" context task weave_task_main(input int task_id);
  import "DPI-C" function int weave_test_status();
  // Named edges shared with C++ (include/weave/sv.hpp): the name is the binding, so whichever side
  // is built first registers the id and the other one adopts it — class weave_edge in
  // weave_edge.svh. import: "the id registered for this name, -1 if C++ has not registered it yet";
  // the reverse direction publishes the id the testbench created and marks the name as claimed.
  import "DPI-C" function int weave_sv_edge_id(input string name);
  import "DPI-C" function void weave_sv_edge_bind(input string name, input int ev_id);

  // C++ → SV
  export "DPI-C" function weave_sv_spawn;
  export "DPI-C" function weave_sv_trigger;
  export "DPI-C" function weave_sv_create_event;
  export "DPI-C" function weave_sv_destroy_event;
  export "DPI-C" function weave_sv_ticks_per_sec;
  export "DPI-C" function weave_sv_now_ticks;
  export "DPI-C" function weave_sv_current_task;
  export "DPI-C" function weave_sv_set_owner;
  export "DPI-C" function weave_sv_set_root_done_ev;
  export "DPI-C" task weave_sv_wait;
  export "DPI-C" task weave_sv_wait_done;
  export "DPI-C" function weave_sv_fatal;

`endif  // WEAVE_DPI_SVH
