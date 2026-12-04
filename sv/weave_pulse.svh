`ifndef WEAVE_PULSE_SVH
`define WEAVE_PULSE_SVH

  // ── caller-owned pulse (include/weave/event.hpp, weave::Pulse) ──────────
  // `weave_edge` is one event per *name*: shared by every user of the name, alive for the whole run,
  // never destroyed. That is what a cross-language binder needs, and exactly what a per-object
  // wakeup cannot use — a transient object per request needs an event of its own that goes away with
  // it. `weave_pulse` is that half: every instance owns a private event id, `close()` destroys it,
  // and the semantics match `weave::Pulse` — nothing is latched, so a fire with no waiter is lost and
  // a waiter that started after a fire never sees it. `generation()` lets a caller detect the fire it
  // missed.
  //
  // `hit` is decided by the fire count, not by the wait status: the status leg uses the time-slot
  // sticky flag, which cannot tell a fire older than the wait apart from a fresh one (see the
  // suspension model at the top of weave_pkg.sv). `fires_` moves only on a fire, so `generation()` means
  // the same thing as in C++; a close releases the waiters and is reported by `is_closed()`.
  //
  // close() releases the waiters it finds and only then destroys the event — an id must not vanish
  // under a registered waiter (port guarantee 3). The last waiter out rings a drain event, so the
  // handshake is an event, not a sleep.
  class weave_pulse;
    // No user of this class has any business poking at these: the surface is the methods below.
    local int id_ = -1;
    local longint fires_ = 0;
    local int waiters_ = 0;
    local int drain_id_ = -1;
    local bit closed_ = 1'b0;

    function new();
      id_ = weave_sv_create_event_();
    endfunction

    function bit is_closed();
      return closed_;
    endfunction

    function longint generation();
      return fires_;
    endfunction

    function void fire();
      if (closed_) return;
      fires_++;
      weave_sv_trigger_(id_);
    endfunction

    // Named wait_pulse, not wait: `wait` is a SystemVerilog keyword. Unbounded — a caller that must
    // not block uses wait_pulse_for, whose bound is the only way out of a wait nobody fires.
    task wait_pulse();
      int status;
      if (closed_) return;
      waiters_++;
      weave_sv_wait_(id_, -1, -1, status);
      leave_();
    endtask

    // Bounded form, the twin of the C++ `bool Pulse::wait(duration)`: the bound is a duration in
    // femtoseconds (weave_ns/weave_us/...), and a sub-tick duration rounds up to one tick. A fire *or*
    // a close releases the wait and counts as a hit — the generation moves only on a fire, so a
    // close is recognised by is_closed(). A non-positive bound is a query, answered without
    // suspending and never as a hit, because nothing is latched.
    task wait_pulse_for(input longint timeout_fs, output bit hit);
      int status;
      longint ticks;
      longint base;
      hit = 1'b0;
      if (closed_) return;
      ticks = weave_sv_to_ticks_(timeout_fs);
      if (ticks <= 0) return;
      base = fires_;
      waiters_++;
      weave_sv_wait_(id_, ticks, -1, status);
      hit = ((fires_ != base) || closed_) ? 1'b1 : 1'b0;
      leave_();
    endtask

    // Idempotent. Releases the current waiters — they must wake up to observe the closed state — and
    // destroys the event, which is the whole point of owning the id.
    task close();
      int status;
      if (closed_) return;
      closed_ = 1'b1;
      weave_sv_trigger_(id_);
      if (waiters_ > 0) begin
        drain_id_ = weave_sv_create_event_();
        weave_sv_wait_(drain_id_, -1, -1, status);
        weave_sv_destroy_event_(drain_id_);
        drain_id_ = -1;
      end
      weave_sv_destroy_event_(id_);
      id_ = -1;
    endtask

    // One non-suspending step, so close() either finds a waiter still registered or finds the pulse
    // empty — never a half-decremented count.
    local function void leave_();
      waiters_--;
      if (closed_ && waiters_ == 0 && drain_id_ >= 0) weave_sv_trigger_(drain_id_);
    endfunction
  endclass

`endif  // WEAVE_PULSE_SVH
