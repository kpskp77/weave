`ifndef WEAVE_EVENT_SVH
`define WEAVE_EVENT_SVH

  // Event table: the sole owner of SV events; the C++ side only holds int ids. Events are stored
  // directly (no class wrapper) — an associative-array element materialises on first use, so
  // create_event only hands out a fresh id and the event object comes into being on its first
  // trigger / .triggered check. This avoids a class allocation per event (the class-wrapped form
  // scales super-linearly in VCS once events number in the hundreds of thousands).
  event ev_table [int];
  int ev_next_id = 0;
  int root_done_ev = -1;

  // ── waiter registry ─────────────────────────────────────────────────────
  // One entry per suspended waiter, keyed by a never-recycled wait id (so a late deadline can never
  // be mistaken for a newer wait, and a stale wakeup can never be taken for a fresh one).
  // w_state is the durable decision — 0 = waiting, 1 = woken by an event / abort trigger,
  // 2 = woken by the timer service — and w_evt is the private edge that actually resumes the
  // waiter (see the suspension model above: observing w_state level-sensitively is O(N²)).
  int w_state   [int];
  longint w_due [int];  // absolute deadline in ticks (present only while a timeout is armed)
  event w_evt   [int];  // this waiter's wakeup edge; never observed through .triggered
  int w_next = 0;
  // Reverse index event/abort id → the wait ids registered on it, so a trigger rings exactly those
  // waiters instead of walking the whole registry (that walk is O(waiters) per trigger, i.e. also
  // quadratic for a workload that keeps N waits alive while triggering N times). Every entry is
  // unlinked in the same step of weave_sv_wait that deletes w_state.
  int w_idx [int][int];

  // Synchronous wakeup (≡ sc_event::notify): the event table trigger keeps wait (ev.triggered)
  // users working, and the reverse index makes exactly the waiters registered on this id runnable.
  // Writing w_state / ringing w_evt only schedules those processes; it never runs them inline, so
  // the core's "at most one process executes C++ bookkeeping" invariant still holds.
  function automatic void weave_sv_trigger(input int ev_id);
    ->ev_table[ev_id];
    if (w_idx.exists(ev_id))
      foreach (w_idx[ev_id][wd])
        if (w_state[wd] == 0) begin
          // Durable state first, then the edge: a waiter that has not reached its @ yet sees the
          // flag and never blocks, the one already blocked is resumed by the event.
          w_state[wd] = 1;
          ->w_evt[wd];
        end
  endfunction

  function automatic int weave_sv_create_event();
    int id = ev_next_id++;
    return id;  // ev_table[id] materialises lazily on first trigger / .triggered check
  endfunction

  function automatic void weave_sv_destroy_event(input int ev_id);
    ev_table.delete(ev_id);
    w_idx.delete(ev_id);  // no waiter may survive its event's destruction (port guarantee 3)
  endfunction

  function automatic void weave_sv_set_root_done_ev(input int ev_id);
    root_done_ev = ev_id;
  endfunction

`endif  // WEAVE_EVENT_SVH
