`ifndef WEAVE_TIME_SVH
`define WEAVE_TIME_SVH

  // The 1s time literal converts to a tick count using this package's timeunit
  // (timeunit=1ps → 10^12)
  function automatic longint weave_sv_ticks_per_sec_();
    return 1s;
  endfunction

  // ── time: one unit, femtoseconds ────────────────────────────────────────
  // A duration is a signed int64 count of femtoseconds on both sides — the unit of the C++
  // `duration` (include/weave/time.hpp) and of every SV argument that carries a duration. Ticks are
  // this package's time resolution: they appear inside the wait/timer layer, and
  // weave_sv_to_ticks_ / weave_sv_from_ticks_ are the only place the two meet.
  //
  // A duration cannot ride on a `time` argument: a `time` value crosses a scope boundary as a bare
  // integer in the CALLER's timeunit, and SystemVerilog converts nothing (verified on VCS: a 10ns
  // literal passed from a 1ns module arrives here as 10, i.e. 1000× short of its 10^10 ticks).
  // These constructors are therefore the only unit-safe way to write one, from any scope.
  //
  // Bounds mirror the C++ pair (src/core/time.cpp): to_ticks rounds up — a positive duration always
  // waits at least one tick, so a sub-tick bound never turns into "do not wait" — and clamps a
  // non-positive duration to 0 ticks; from_ticks saturates at the int64 ends instead of wrapping
  // (int64 fs is ~2.56 h of simulated time).
  //
  // Every literal below is width-sized on purpose: an unsized decimal is 32-bit in VCS, and
  // 10^15 truncates to a negative int — the same trap tests/weave_tb.sv documents on its own
  // comparison.
  localparam longint WEAVE_FS_PER_SEC = 64'd1000000000000000;
  localparam longint WEAVE_FS_MAX = 64'h7FFF_FFFF_FFFF_FFFF;
  localparam longint WEAVE_FS_MIN = 64'h8000_0000_0000_0000;

  // Femtoseconds per tick: the inverse of the line above, exact for every timeunit that divides a
  // second into 10^k (1ps → 1000).
  function automatic longint weave_sv_fs_per_tick_();
    return WEAVE_FS_PER_SEC / weave_sv_ticks_per_sec_();
  endfunction

  // Unit constructors, the spelling of the C++ literals (10_ns ↔ weave_ns(10)). An out-of-range
  // count ends the run, the same verdict an out-of-range C++ literal gets at compile time — the
  // count is never allowed to wrap.
  function automatic longint weave_sv_scaled_fs_(input longint n, input longint fs_per_unit);
    if (n > 0 && n > WEAVE_FS_MAX / fs_per_unit)
      weave_sv_fatal_($sformatf("weave: duration exceeds int64 femtoseconds (~2.56 h): %0d", n));
    if (n < 0 && n < WEAVE_FS_MIN / fs_per_unit)
      weave_sv_fatal_($sformatf("weave: duration exceeds int64 femtoseconds (~2.56 h): %0d", n));
    return n * fs_per_unit;
  endfunction

  function automatic longint weave_s(input longint n);
    return weave_sv_scaled_fs_(n, WEAVE_FS_PER_SEC);
  endfunction

  function automatic longint weave_ms(input longint n);
    return weave_sv_scaled_fs_(n, 64'd1000000000000);
  endfunction

  function automatic longint weave_us(input longint n);
    return weave_sv_scaled_fs_(n, 64'd1000000000);
  endfunction

  function automatic longint weave_ns(input longint n);
    return weave_sv_scaled_fs_(n, 64'd1000000);
  endfunction

  function automatic longint weave_ps(input longint n);
    return weave_sv_scaled_fs_(n, 64'd1000);
  endfunction

  function automatic longint weave_fs(input longint n);
    return n;
  endfunction

  // Duration → ticks: quotient plus remainder rather than (fs + per - 1) / per, because that
  // addition itself can overflow near the top of the range.
  function automatic longint weave_sv_to_ticks_(input longint fs);
    longint per;
    if (fs <= 0) return 0;
    per = weave_sv_fs_per_tick_();
    return fs / per + ((fs % per) != 0 ? 1 : 0);
  endfunction

  function automatic longint weave_sv_from_ticks_(input longint ticks);
    longint per;
    per = weave_sv_fs_per_tick_();
    if (ticks > WEAVE_FS_MAX / per) return WEAVE_FS_MAX;
    if (ticks < WEAVE_FS_MIN / per) return WEAVE_FS_MIN;
    return ticks * per;
  endfunction

  // Current simulation time in ticks (timeunit=1ps → $time already counts in 1ps units).
  // $time, never $realtime: simulation time is an exact integer tick count, and a real-typed
  // value would round the DPI return into a float.
  function automatic longint weave_sv_now_ticks_();
    return longint'($time);
  endfunction

  // The same instant in the duration unit, so `weave_sv_now_fs() + weave_ns(10)` is a deadline in
  // the arithmetic the C++ side uses, and `deadline - weave_sv_now_fs()` a remaining duration.
  function automatic longint weave_sv_now_fs();
    return weave_sv_from_ticks_(weave_sv_now_ticks_());
  endfunction

`endif  // WEAVE_TIME_SVH
