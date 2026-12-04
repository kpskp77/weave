`ifndef WEAVE_DPI_SVH
`define WEAVE_DPI_SVH

  // ── DPI symbol table ────────────────────────────────────────────────────────────────────────────
  // The whole C++↔SV surface, in one place: every one of these symbols is private to weave and
  // carries the trailing underscore of a private name on *both* sides of the boundary
  // (src/backend/svdpi.cpp declares exactly these spellings), so no import needs a c_name mapping
  // and a mismatch is a link error instead of a silently unresolved import.
  //
  // context where the C++ entry reaches a task: the body may touch the simulation (weave_task_main_)
  // or be called from a process whose DPI scope is the consumer's package (weave_start_), and the
  // backend fixes the scope around every call it makes in the other direction.

  // SV → C++
  import "DPI-C" context function void weave_start_();
  import "DPI-C" context task weave_task_main_(input int task_id);
  import "DPI-C" function int weave_test_status_();
  // Named edges shared with C++ (include/weave/sv.hpp): the name is the binding, so whichever side
  // is built first registers the id and the other one adopts it — class weave_edge in
  // weave_edge.svh. import: "the id registered for this name, -1 if C++ has not registered it yet";
  // the reverse direction publishes the id the testbench created and marks the name as claimed.
  import "DPI-C" function int weave_sv_edge_id_(input string name);
  import "DPI-C" function void weave_sv_edge_bind_(input string name, input int ev_id);

  // C++ → SV
  export "DPI-C" function weave_sv_spawn_;
  export "DPI-C" function weave_sv_trigger_;
  export "DPI-C" function weave_sv_create_event_;
  export "DPI-C" function weave_sv_destroy_event_;
  export "DPI-C" function weave_sv_ticks_per_sec_;
  export "DPI-C" function weave_sv_now_ticks_;
  export "DPI-C" function weave_sv_current_task_;
  export "DPI-C" function weave_sv_set_owner_;
  export "DPI-C" function weave_sv_set_root_done_ev_;
  export "DPI-C" task weave_sv_wait_;
  export "DPI-C" task weave_sv_wait_done_;
  export "DPI-C" function weave_sv_fatal_;

`endif  // WEAVE_DPI_SVH
