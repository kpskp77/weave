#pragma once

// Core internals shared across the core: task bookkeeping + the single blocking point. Not a
// public API; only src/core and src/backend may use it.

#include <cstddef>
#include <cstdint>
#include <deque>
#include <exception>
#include <functional>
#include <string>
#include <utility>
#include <vector>
#include <weave/task.hpp>
#include <weave/time.hpp>

#include "port.hpp"

namespace weave {
namespace detail {

enum class TaskState { PENDING, RUNNING, WAITING, DONE, FAILED, CANCELLED };

inline bool terminal(TaskState s) {
  return s == TaskState::DONE || s == TaskState::FAILED || s == TaskState::CANCELLED;
}

enum WaitStatus : int { WS_EVENT = 0, WS_TIMEOUT = 1, WS_ABORTED = 2 };

// Scope-exit action: runs f on destruction (unless release() was called). f must be written to
// noexcept semantics — destructors do not throw, so any violation of port::destroy_event's
// invariant terminates instead of silently replacing the exception currently propagating. Use it
// only for cleanup "inside a scope" (unlinking/destroying/resetting flags); ownership that crosses
// scopes or object lifetimes still needs an explicit member + destructor (see AsCompleted::Impl,
// TaskRecord::abort_ev).
template <class F>
class scope_exit {
public:
  explicit scope_exit(F f) noexcept : f_(std::move(f)) {}
  scope_exit(scope_exit&& o) noexcept
      : f_(std::move(o.f_)), armed_(std::exchange(o.armed_, false)) {}
  scope_exit(const scope_exit&) = delete;
  scope_exit& operator=(const scope_exit&) = delete;
  scope_exit& operator=(scope_exit&&) = delete;
  ~scope_exit() noexcept {
    if (armed_) f_();
  }
  void release() noexcept { armed_ = false; }

private:
  F f_;
  bool armed_ = true;
};

// Factory: saves writing the type name at call sites (C++17 floor, no CTAD reliance).
template <class F>
scope_exit<F> on_scope_exit(F f) {
  return scope_exit<F>(std::move(f));
}

struct TaskRecord {
  std::string name;
  std::function<void()> body;
  TaskState state = TaskState::PENDING;
  std::exception_ptr eptr;
  // Set once the failure has been retrieved (Task::await / a combinator's collection) or reported
  // through the unretrieved-failure sweep — the analogue of asyncio's "Task exception was never
  // retrieved" bookkeeping, which fires at most once per task. Only meaningful in FAILED.
  bool eptr_retrieved = false;
  int abort_ev = -1;  // Per-task private cancel event (attached as a leg to every blocking wait)
  int done_ev = -1;   // Task completion event (monotonic, may be awaited by any number of parties)
  bool cancel_armed = false;
  // Matches asyncio Task.cancel(msg)'s _cancel_message: the cancellation reason recorded by
  // cancel(), whose c_str() is used when injecting CancelledError; it is kept after the task enters
  // CANCELLED so that a rethrow at await yields the same msg.
  std::string cancel_msg;
  std::vector<std::function<void()>> done_callbacks;
  // Current blocking point for the wait-graph diagnostics (include/weave/debug.hpp): the backend
  // event the task is held on and the simulation time at which it blocked. wait_ev stays -1 for a
  // PENDING/RUNNING task, so a snapshot can tell "blocked" from "not blocked" without a second
  // state field; the pair is cleared on every exit path from backend_wait, including the
  // cancellation throw.
  int wait_ev = -1;
  time_point wait_since;
};

// Defined in task.cpp. Index = id - 1: ids increase from 1 and are never recycled, hence a
// sequential container instead of a hash map; deque's push_back does not invalidate references to
// existing elements, which satisfies "a TaskRecord& may be held across a blocking point"
// (vector reallocation would move them, so it cannot be used).
// Note: ids are derived from g_tasks.size() (see create_task) rather than kept in a separate
// counter — otherwise, if create_event/push_back threw, the id would already be consumed while the
// record never landed, permanently skewing the id→index mapping.
extern std::deque<TaskRecord> g_tasks;
extern int g_root;

TaskRecord& record(int id);
TaskRecord& current();

// A non-task process blocked in an ownerless wait (see Ownerless below). Diagnostic only: it
// has no TaskRecord, no task id and nothing that could cancel it, so it is kept in a list of its
// own instead of being given a fabricated task identity. `primitive` points at a string literal
// (every caller passes one), so the entry neither owns nor allocates a name; `ticket` is what the
// retraction guard matches, because the list may grow while this wait is parked.
struct OwnerlessWait {
  std::uint64_t ticket = 0;
  const char* primitive = nullptr;
  int ev_id = -1;  // Backend event id, or -1 for a timer-only wait (sleep)
  time_point since;
};

// Defined in task.cpp. Read by debug::snapshot and debug::dump (the fatal report included), written
// only by backend_wait's ownerless branch and its retraction guard — both non-suspending.
extern std::vector<OwnerlessWait> g_ownerless_waits;

// One FAILED task whose exception nobody ever retrieved — the entries consumed by
// take_unretrieved_failures().
struct UnretrievedFailure {
  int task_id = -1;
  std::string task_name;
  std::string what;  // The failure's what() text ("non-std exception" for a foreign throw)
};

// Every FAILED task whose exception has never been retrieved (awaited, gathered, collected by a
// combinator) nor reported before — and marks each as reported, so the report fires at most once
// per task. This is the analogue of asyncio's "Task exception was never retrieved" warning: the
// registered-test driver (src/core/registry.cpp) calls it after every test and prints the entries;
// a task that fails and is never awaited shows up exactly once, between that test's [PASS]/[FAIL]
// line and the next test's. Like asyncio, reporting is warning-only: it does not fail the run.
// Pure bookkeeping walk: no suspension, no task context needed, never touches the simulation
// state (allocation failures propagate, as in snapshot()).
std::vector<UnretrievedFailure> take_unretrieved_failures();

// The task whose body the executing process is running, or -1 when there is none: the identity is
// the backend's (port::owner_task), which keeps it per simulation process — a slice of another task
// can therefore never overwrite it. Non-suspending and non-throwing, unlike current().
int current_id() noexcept;

// Whether a wait may happen without a task context. Leaf waits and synchronization composite waits
// (sleep, Event/Pulse/sv::Edge waits, gather, and the Event-backed primitives
// Lock/Semaphore/Barrier/Queue/Condition) allow it: they park through leaf waits, so an ownerless
// caller loses nothing but cancellation — it still appears in the diagnostics through
// g_ownerless_waits, and it may bound its wait with a timeout leg. The task-lifecycle composite
// waits (Task::await, wait_for, timeout, wait, as_completed::next, TaskGroup::wait) reject it:
// they need the caller's TaskRecord, so the violation is reported through fatal_report.
enum class Ownerless { Forbid, Allow };

// "where the violation was detected" for fatal_report's site clause: file:line, plus the primitive
// in `what`. __func__ is deliberately not concatenated — it is a predefined identifier rather than
// a macro, so it cannot be spliced into a literal at compile time.
#define WEAVE_DETAIL_STRINGIFY2(x) #x
#define WEAVE_DETAIL_STRINGIFY(x) WEAVE_DETAIL_STRINGIFY2(x)
#define WEAVE_SITE (__FILE__ ":" WEAVE_DETAIL_STRINGIFY(__LINE__))

// The single blocking point: every primitive enters the backend wait through here. Duties: identity
// resolution (port::owner_task) → cancel pre-check → state marking → cancellation injection.
// The suspended party is always current(): under asyncio semantics a suspension is always a
// self-suspension (operating on other tasks is always wakeup/cancellation, never suspension), so
// no external task record is accepted as a parameter.
//
// `primitive` only labels an ownerless suspension for the diagnostics (a string literal such as
// "Event::wait"); owned suspensions ignore it.
int backend_wait(int ev_id, std::int64_t timeout_ticks, Ownerless ownerless = Ownerless::Forbid,
                 const char* primitive = nullptr);

// The report pipeline behind every run-ending diagnosis: composes the headline (a null site omits
// the "site …" clause), logs it through simlog at critical, dumps the wait graph, flushes the trace
// and ends the run through port::fatal (never returns, never throws — the diagnosis travels on the
// backend's own failure channel). Two call shapes, one pipeline; the `site` argument says whose
// verdict this is:
//   · fatal_report(WEAVE_SITE, what) — a broken premise of the core, one of the five sites
//     (self-await, TaskGroup child waiting on its own group, shield() on the running task, a
//     blocking primitive with no task context, a suspension after the body returned). Violations
//     that are *state-independent* come here instead of throwing because the core cannot guarantee
//     the caller's catch: the exception would either be swallowed — leaving a run that can only
//     hang looking green, since there is no failing task to report — or, at a site reached without
//     a task context, unwind through the simulator into a consumer's own DPI export, which is
//     undefined behaviour weave cannot guard. Sites where nothing was mutated and the caller can
//     recover (Lock/Semaphore misuse, combinator misuse) still throw std::logic_error.
//   · fatal_report(nullptr, what) — the public weave::fatal(): a consumer's own unrecoverable
//     verdict, which has no source location of its own, so the identity stays the only
//     parenthetical. weave::fatal is the only caller that passes nullptr.
//
// site: the diagnostic location, built from WEAVE_SITE, or nullptr for weave::fatal; what: one
// line, no trailing period.
[[noreturn]] void fatal_report(const char* site, const char* what);

void dispatch_completed(TaskRecord& r);
void add_done_callback(int id, std::function<void()> cb);

// Defined in time.cpp: femtoseconds → backend ticks (rounded up; 0 stays 0) and its truncating
// inverse, used by now() to put the backend's tick reading back into the public unit.
std::int64_t to_ticks(duration d);
duration from_ticks(std::int64_t ticks);

}  // namespace detail
}  // namespace weave
