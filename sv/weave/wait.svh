`ifndef WEAVE_WAIT_SVH
`define WEAVE_WAIT_SVH

  // ── the one blocking primitive ──────────────────────────────────────────
  // Three legs: event / timeout / cancel.
  //   ev_id < 0           → no event leg (pure sleep)
  //   timeout_ticks < 0   → no timeout leg (wait forever)
  // status: 0=event hit  1=timeout  2=cancelled (cancel wins same-slot conflicts)
  task automatic weave_sv_wait_(input int ev_id, input longint timeout_ticks, input int abort_id,
                               output int status);
    int wd;
    weave_timer_start_once_();
    wd = w_next_++;
    w_state_[wd] = 0;
    if (ev_id >= 0) w_idx_[ev_id][wd] = 1;
    if (abort_id >= 0) w_idx_[abort_id][wd] = 1;
    if (timeout_ticks >= 0) begin
      w_due_[wd] = longint'($time) + timeout_ticks;
      heap_push_(w_due_[wd], wd);
      timer_poke_gen_++;  // let the service shorten its sleep if this deadline comes first
    end
    // The only suspension: the registration above, the state check and the yield are one kernel
    // action, so no trigger can slip in between (the SV analogue of sc_core::wait(e | ab)).
    if (w_state_[wd] == 0) @(w_evt_[wd]);
    // Same decision order as src/backend/systemc.cpp after its wait: the cancel leg wins a
    // same-slot conflict, then the event leg (compared via the time-slot sticky flag, which is
    // exactly the "triggered in this slot" question), and only otherwise was it the timeout leg.
    if (abort_id >= 0 && ev_table_.exists(abort_id) && ev_table_[abort_id].triggered)
      status = 2;
    else if (ev_id >= 0 && ev_table_.exists(ev_id) && ev_table_[ev_id].triggered)
      status = 0;
    else status = 1;
    w_state_.delete(wd);
    w_evt_.delete(wd);
    if (ev_id >= 0 && w_idx_.exists(ev_id)) begin
      w_idx_[ev_id].delete(wd);
      if (w_idx_[ev_id].num() == 0) w_idx_.delete(ev_id);
    end
    if (abort_id >= 0 && w_idx_.exists(abort_id)) begin
      w_idx_[abort_id].delete(wd);
      if (w_idx_[abort_id].num() == 0) w_idx_.delete(abort_id);
    end
    if (w_due_.exists(wd)) begin
      w_due_.delete(wd);
      timer_poke_gen_++;  // the service may be sleeping on a deadline that just disappeared
    end
  endtask

  // Test wait chain: the harness suspends here until the root task finishes
  task automatic weave_sv_wait_done_();
    wait (ev_table_[root_done_ev_].triggered);
  endtask

`endif  // WEAVE_WAIT_SVH
