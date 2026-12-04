`ifndef WEAVE_EVENT_SVH
`define WEAVE_EVENT_SVH

  // ── event table ─────────────────────────────────────────────────────────
  // The sole owner of SV events; the C++ side only holds int ids. Events are stored
  // directly (no class wrapper) — an associative-array element materialises on first use, so
  // create_event only hands out a fresh id and the event object comes into being on its first
  // trigger / .triggered check. This avoids a class allocation per event (the class-wrapped form
  // scales super-linearly in VCS once events number in the hundreds of thousands).
  event ev_table_ [int];
  int ev_next_id_ = 0;
  int root_done_ev_ = -1;

  // ── waiter registry ─────────────────────────────────────────────────────
  // One entry per suspended waiter, keyed by a never-recycled wait id (so a late deadline can never
  // be mistaken for a newer wait, and a stale wakeup can never be taken for a fresh one).
  // w_state_ is the durable decision — 0 = waiting, 1 = woken by an event / abort trigger,
  // 2 = woken by the timer service — and w_evt_ is the private edge that actually resumes the
  // waiter (see the suspension model above: observing w_state_ level-sensitively is O(N²)).
  int w_state_   [int];
  longint w_due_ [int];  // absolute deadline in ticks (present only while a timeout is armed)
  event w_evt_   [int];  // this waiter's wakeup edge; never observed through .triggered
  int w_next_ = 0;
  // Reverse index event/abort id → the wait ids registered on it, so a trigger rings exactly those
  // waiters instead of walking the whole registry (that walk is O(waiters) per trigger, i.e. also
  // quadratic for a workload that keeps N waits alive while triggering N times). Every entry is
  // unlinked in the same step of weave_sv_wait_ that deletes w_state_.
  int w_idx_ [int][int];

  // Synchronous wakeup (≡ sc_event::notify): the event table trigger keeps wait (ev.triggered)
  // users working, and the reverse index makes exactly the waiters registered on this id runnable.
  // Writing w_state_ / ringing w_evt_ only schedules those processes; it never runs them inline, so
  // the core's "at most one process executes C++ bookkeeping" invariant still holds.
  function automatic void weave_sv_trigger_(input int ev_id);
    ->ev_table_[ev_id];
    if (w_idx_.exists(ev_id))
      foreach (w_idx_[ev_id][wd])
        if (w_state_[wd] == 0) begin
          // Durable state first, then the edge: a waiter that has not reached its @ yet sees the
          // flag and never blocks, the one already blocked is resumed by the event.
          w_state_[wd] = 1;
          ->w_evt_[wd];
        end
  endfunction

  function automatic int weave_sv_create_event_();
    int id = ev_next_id_++;
    return id;  // ev_table_[id] materialises lazily on first trigger / .triggered check
  endfunction

  function automatic void weave_sv_destroy_event_(input int ev_id);
    ev_table_.delete(ev_id);
    w_idx_.delete(ev_id);  // no waiter may survive its event's destruction (port guarantee 3)
  endfunction

  function automatic void weave_sv_set_root_done_ev_(input int ev_id);
    root_done_ev_ = ev_id;
  endfunction

`endif  // WEAVE_EVENT_SVH
