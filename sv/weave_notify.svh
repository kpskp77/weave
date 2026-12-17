`ifndef WEAVE_NOTIFY_SVH
`define WEAVE_NOTIFY_SVH

  // ── SystemVerilog-only caller-owned notification ─────────────────────────
  // Wait semantics match a native SystemVerilog event (`->e` / `@e`): nothing is latched, so a
  // notification with no waiter is lost and a waiter that started after one never sees it.
  // `wait_notify_for` adds a timeout, and `generation()` lets a caller detect the notification it
  // missed. Every instance owns a private event id and `close()` destroys it. There is no C++
  // handle and no name binding: only SystemVerilog code holding this object can notify or wait on
  // it.
  //
  // `hit` is decided by the notification count, not by the wait status: the status leg uses the
  // time-slot sticky flag, which cannot tell a notification older than the wait apart from a fresh
  // one (see the suspension model at the top of weave_pkg.sv). `count_` moves only on notify(), so
  // `generation()` counts notifications; a close releases the waiters and is reported by
  // `is_closed()`.
  //
  // close() never suspends, so it is a function and a caller that must not block can still use it.
  // It releases the waiters it finds and hands the id to the last one out, destroying it inline
  // when it finds nobody registered — an id must not vanish under a registered waiter (port
  // guarantee 3), and `waiters_ == 0` *is* "nobody is registered".
  class weave_notify;
    // No user of this class has any business poking at these: the surface is the methods below.
    local int id_ = -1;
    local longint count_ = 0;
    local int waiters_ = 0;
    local bit closed_ = 1'b0;

    function new();
      id_ = weave_sv_create_event_();
    endfunction

    function bit is_closed();
      return closed_;
    endfunction

    function longint generation();
      return count_;
    endfunction

    function void notify();
      if (closed_) return;
      count_++;
      weave_sv_trigger_(id_);
    endfunction

    // Named wait_notify, not wait: `wait` is a SystemVerilog keyword. Unbounded — a caller that
    // must not block uses wait_notify_for, whose bound is the only way out of a wait nobody
    // notifies.
    task wait_notify();
      int status;
      if (closed_) return;
      waiters_++;
      weave_sv_wait_(id_, -1, -1, status);
      leave_();
    endtask

    // Bounded form (the timeout a native event lacks): the bound is a duration in femtoseconds
    // (weave_ns/weave_us/...), and a sub-tick duration rounds up to one tick. A notification *or*
    // a close releases the wait and counts as a hit — the count moves only on notify(), so a close
    // is recognised by is_closed(). A non-positive bound is a query, answered without suspending
    // and never as a hit, because nothing is latched.
    task wait_notify_for(input longint timeout_fs, output bit hit);
      int status;
      longint ticks;
      longint base;
      hit = 1'b0;
      if (closed_) return;
      ticks = weave_sv_to_ticks_(timeout_fs);
      if (ticks <= 0) return;
      base = count_;
      waiters_++;
      weave_sv_wait_(id_, ticks, -1, status);
      hit = ((count_ != base) || closed_) ? 1'b1 : 1'b0;
      leave_();
    endtask

    // Idempotent. Releases the current waiters — they must wake up to observe the closed state —
    // and destroys the event, which is the whole point of owning the id. A function: with nobody
    // parked the id goes right here, otherwise the last waiter out returns it from leave_(), in the
    // same non-suspending step that retracts its registration.
    function void close();
      if (closed_) return;
      closed_ = 1'b1;
      weave_sv_trigger_(id_);
      if (waiters_ == 0) begin
        weave_sv_destroy_event_(id_);
        id_ = -1;
      end
    endfunction

    // One non-suspending step, so close() either finds a waiter still registered or finds the
    // notification empty — never a half-decremented count. The waiter that takes the count to zero
    // while the object is closed is the one that returns the id: `waiters_ == 0` is exactly "no
    // registration left", and the retraction must not be separable from the destroy by a trigger.
    local function void leave_();
      waiters_--;
      if (closed_ && waiters_ == 0 && id_ >= 0) begin
        weave_sv_destroy_event_(id_);
        id_ = -1;
      end
    endfunction
  endclass

`endif  // WEAVE_NOTIFY_SVH
