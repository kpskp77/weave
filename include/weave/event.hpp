#pragma once

// Event and Pulse primitives. Event semantics follow asyncio.Event; set/clear races use edge
// semantics: every waiter present at set() time counts as woken, and is released even if clear()
// follows immediately.
//
// Pulse is the edge-only sibling, for sources whose native semantics are "-> ev" (a SystemVerilog
// event): fire() wakes exactly the waiters present at that instant and leaves nothing behind, so a
// caller that starts waiting *after* the pulse has gone by stays blocked instead of consuming an
// edge that never belonged to it. Mapping an SV event onto the sticky Event would turn that into a
// silent false positive; that is why both exist rather than one flag parameter.

#include <cstdint>
#include <memory>
#include <weave/time.hpp>

namespace weave {

class Event {
public:
  Event();

  void wait();            // Blocks until set(); returns immediately if already set
  void set();             // Sets the flag and wakes all current waiters
  void clear() noexcept;  // Clears the flag (does not affect waiters already woken by set)
  [[nodiscard]] bool is_set() const noexcept;

  // Bounded form: true when released by set(), false when the timeout expired first. An already
  // set flag still passes immediately; a non-positive timeout is a plain query (true if set, else
  // false, no suspension). Cancellation is unchanged — an owning task that is cancelled here gets
  // CancelledError, never a false return. A leaf wait, so it is also usable outside a task context
  // (a testbench process), where the timeout is the only way to leave it.
  [[nodiscard]] bool wait(duration timeout);

private:
  bool wait_impl(std::int64_t timeout_ticks);
  struct Impl;
  std::shared_ptr<Impl> impl_;
};

// Edge-triggered pulse (no asyncio counterpart, hence C++ naming). Copies share the same pulse,
// like Event::Impl does.
class Pulse {
public:
  Pulse();

  // Blocks until the next fire(); a fire() that happened before this call is NOT remembered. A leaf
  // wait: it may also run outside a task context (a testbench process has nothing to cancel).
  void wait();

  // Bounded form: true when released by a fire(), false when the timeout expired first. A Pulse
  // latches nothing, so a non-positive timeout is false immediately (no suspension). Cancellation
  // still throws CancelledError for an owning task.
  [[nodiscard]] bool wait(duration timeout);

  // Wakes every waiter present right now and advances generation(). Leaves no flag behind: a later
  // wait() blocks for a new pulse. Never suspends.
  void fire();

  // Number of fire() calls so far. A caller that was busy between two of its own waits can snapshot
  // this before and compare after, to find out whether it missed an edge (the primitive itself
  // cannot tell it). Never suspends.
  [[nodiscard]] std::uint64_t generation() const noexcept;

private:
  bool wait_impl(std::int64_t timeout_ticks);
  struct Impl;
  std::shared_ptr<Impl> impl_;
};

}  // namespace weave
