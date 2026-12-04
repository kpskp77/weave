`ifndef WEAVE_TIMER_SVH
`define WEAVE_TIMER_SVH

  // Timer service rendezvous: a level counter, not an event, so a deadline registered while the
  // service is between "scan the deadlines" and "go to sleep" cannot be lost.
  int timer_poke_gen = 0;
  bit timer_started = 0;

  // ── timer deadline heap ─────────────────────────────────────────────────
  // A binary min-heap over the armed deadlines, so the service finds the earliest deadline and
  // drains the expired ones in O(log N) each. Entries are never removed out-of-band: a deadline
  // whose waiter was woken/cancelled leaves a stale entry that is discarded lazily when it
  // surfaces (heap_valid). Wait ids are never re-armed, so (due, wd) identifies an entry uniquely.
  longint t_due [$];
  int t_wd    [$];

  function automatic int heap_valid(input int i);
    return i < t_due.size() && w_due.exists(t_wd[i]) && w_due[t_wd[i]] == t_due[i];
  endfunction

  function automatic void heap_push(input longint due, input int wd);
    int i;
    int p;
    longint pd;
    int pw;
    t_due.push_back(due);
    t_wd.push_back(wd);
    i = t_due.size() - 1;
    while (i > 0) begin
      p = (i - 1) / 2;
      if (t_due[p] <= t_due[i]) break;
      pd = t_due[p]; t_due[p] = t_due[i]; t_due[i] = pd;
      pw = t_wd[p]; t_wd[p] = t_wd[i]; t_wd[i] = pw;
      i = p;
    end
  endfunction

  function automatic void heap_pop();
    int n = t_due.size();
    int i;
    int l;
    int r;
    int m;
    longint td;
    int tw;
    if (n == 0) return;
    t_due[0] = t_due[n - 1];
    t_wd[0] = t_wd[n - 1];
    t_due.pop_back();
    t_wd.pop_back();
    n = t_due.size();
    i = 0;
    while (1) begin
      l = 2 * i + 1;
      r = 2 * i + 2;
      m = i;
      if (l < n && t_due[l] < t_due[m]) m = l;
      if (r < n && t_due[r] < t_due[m]) m = r;
      if (m == i) break;
      td = t_due[i]; t_due[i] = t_due[m]; t_due[m] = td;
      tw = t_wd[i]; t_wd[i] = t_wd[m]; t_wd[m] = tw;
      i = m;
    end
  endfunction

  // ── timer service ───────────────────────────────────────────────────────
  // The only #delay in the backend. Persistent process: it sleeps until the earliest deadline, then
  // fires every expired one (w_state = 2). A deadline registered earlier than the one it is
  // currently sleeping on wakes it early through timer_poke_gen; both branches are level-sensitive,
  // so a poke that arrives just before the service blocks is never lost.
  //
  // Deadlines live in the min-heap above, so "find the earliest" and "drain the expired" are each
  // O(log N). The naive two-scan over the deadline table this replaced is O(armed) per wake —
  // quadratic over a workload that staggers N deadlines, and the biggest remaining cost after the
  // wakeup-edge fix.
  task automatic weave_timer_service();
    forever begin
      int seen;
      longint now;
      longint next_due;
      int wd;
      seen = timer_poke_gen;
      now = longint'($time);
      // Drop stale tops (a deadline already consumed by a woken/cancelled waiter stays in the heap
      // until it surfaces here).
      while (t_due.size() > 0 && !heap_valid(0)) heap_pop();
      if (t_due.size() == 0) begin
        wait (timer_poke_gen != seen);  // nothing armed: sleep until a deadline shows up
        continue;
      end
      next_due = t_due[0];
      if (next_due > now) begin
        fork
          begin : tm_sleep
            #(next_due - now);
          end
          begin : tm_poke
            wait (timer_poke_gen != seen);
          end
        join_any
        // Service-local legs only: this process is started from a task that is not inside a DPI
        // call, so disabling its forks cannot reach another waiter's frame.
        disable fork;
      end
      now = longint'($time);
      // Drain every expired deadline. Pop first, then act, so w_due can be mutated inline (the
      // heap, not the deadline table, is the structure being walked).
      while (t_due.size() > 0) begin
        if (!heap_valid(0)) begin
          heap_pop();
          continue;
        end
        if (t_due[0] > now) break;
        wd = t_wd[0];
        heap_pop();
        if (w_state[wd] == 0) begin
          w_state[wd] = 2;  // same durable-then-ring order as the trigger path
          ->w_evt[wd];
        end
        w_due.delete(wd);
      end
    end
  endtask

  task automatic weave_timer_start_once();
    if (!timer_started) begin
      timer_started = 1;
      fork
        weave_timer_service();
      join_none
    end
  endtask

`endif  // WEAVE_TIMER_SVH
