#include "../core/config.hpp"

#if defined(WEAVE_BACKEND_SVDPI)

// SVDPI backend (default): maps the port contract onto the DPI primitives exported by
// sv/weave/weave_pkg.sv, and provides the bootstrap entries the testbench top needs.
//
// DPI boundary:
//   imports (provided by SV): weave_sv_* — event table, three-legged wait, spawn, task identity
//   exports (this file)     : weave_start_ / weave_test_status_ — tb bootstrap
//                             weave_sv_edge_id_ / weave_sv_edge_bind_ — named cross-language
//                             edges (src/core/sv.cpp)
//   exports (core)          : weave_task_main_ — task dispatch, reached indirectly by SV through
//                             weave_sv_spawn_'s forked process

#include <svdpi.h>

#include <cstdint>
#include <cstdlib>

#include "../core/registry_internal.hpp"
#include "../core/sv_internal.hpp"

extern "C" {
// DPI imports (implemented in the sv/weave/*.svh fragments, provided by the SV side)
void weave_sv_spawn_(int task_id);
void weave_sv_trigger_(int ev_id);
int weave_sv_create_event_();
void weave_sv_destroy_event_(int ev_id);
long long weave_sv_ticks_per_sec_();
long long weave_sv_now_ticks_();
// Task identity of the calling simulation process (0 = no task body); weave_sv_set_owner_ is called
// by the core dispatch entry and 0 clears the entry.
int weave_sv_current_task_();
void weave_sv_set_owner_(int task_id);
void weave_sv_set_root_done_ev_(int ev_id);
int weave_sv_edge_id_(const char* name);
void weave_sv_edge_bind_(const char* name, int ev_id);
void weave_sv_wait_(int ev_id, long long timeout_ticks, int abort_id, int* status);
// Terminates the simulation through $fatal (see weave_sv_fatal_ in sv/weave/fatal.svh): the only
// way the core can end a run it cannot continue, and the only one that keeps the report inside the
// simulator's own failure channel.
void weave_sv_fatal_(const char* msg);
}

// The name of the SystemVerilog package that hosts the DPI exports. Override it with
// -DWEAVE_SV_PACKAGE=... when the SV side is compiled under a different package name or an engine
// resolves package scopes differently; only this C++ side needs the macro.
#ifndef WEAVE_SV_PACKAGE
#define WEAVE_SV_PACKAGE "weave_pkg"
#endif

namespace weave {
namespace port {

// ── DPI scope fixing ────────────────────────────────────────────────────────────────────────────
// The engine resolves a C++→SV call (an `export "DPI-C"` in sv/weave/dpi.svh) through the DPI scope
// of the calling process. A consumer's testbench process imports its own package, not weave_pkg, so
// when C++ is reached through the consumer's own DPI import that scope has no `weave_sv_*` in it
// and VCS 2018.09 aborts the whole run with
//   Error-[DPI-DXFNF] … 'weave_sv_now_ticks_' … is not defined or visible
// on the first suspension or identity query. Every library embedding weave would otherwise have to
// know, cache and restore weave's DPI scope around its own calls into weave — a backend detail
// leaking into every consumer — so the backend does it here, at the only place that knows the
// package: each import below runs under this guard. The caller's scope is restored on the way out
// because the consumer still needs it for its own exports.
namespace {

svScope weave_scope() {
  // One package scope per simulation, and the core guarantees at most one process executes
  // bookkeeping at any moment, so a plain cache needs no locking. A null result (a design that
  // renames the package without defining WEAVE_SV_PACKAGE, or an engine that cannot resolve package
  // scopes) leaves the guard inert: the behaviour is then exactly what it was without the guard,
  // never worse.
  static const svScope scope = svGetScopeFromName(WEAVE_SV_PACKAGE);
  return scope;
}

class DpiScopeGuard {
public:
  DpiScopeGuard() : prev_(svGetScope()) {
    if (const svScope target = weave_scope(); target != nullptr) svSetScope(target);
  }
  ~DpiScopeGuard() {
    if (prev_ != nullptr) svSetScope(prev_);
  }
  DpiScopeGuard(const DpiScopeGuard&) = delete;
  DpiScopeGuard& operator=(const DpiScopeGuard&) = delete;

private:
  svScope prev_;
};

}  // namespace

void spawn(int task_id) {
  const DpiScopeGuard scope;
  weave_sv_spawn_(task_id);
}
void trigger(int ev_id) {
  const DpiScopeGuard scope;
  weave_sv_trigger_(ev_id);
}
int create_event() {
  const DpiScopeGuard scope;
  return weave_sv_create_event_();
}
void destroy_event(int ev_id) {
  const DpiScopeGuard scope;
  weave_sv_destroy_event_(ev_id);
}
std::int64_t ticks_per_sec() {
  const DpiScopeGuard scope;
  return weave_sv_ticks_per_sec_();
}
std::int64_t now_ticks() {
  const DpiScopeGuard scope;
  return weave_sv_now_ticks_();
}
int owner_task() {
  const DpiScopeGuard scope;
  return weave_sv_current_task_();
}
void set_owner_task(int task_id) {
  const DpiScopeGuard scope;
  weave_sv_set_owner_(task_id);
}
void wait(int ev_id, std::int64_t timeout_ticks, int abort_id, int* status) {
  const DpiScopeGuard scope;
  weave_sv_wait_(ev_id, timeout_ticks, abort_id, status);
}

void fatal(const char* msg) {
  // $fatal in the package: it reports the message and ends the simulation immediately (non-zero
  // status), which is exactly the contract — no unwind through any C++ frame, no chance to
  // continue. std::abort() only covers an engine whose $fatal returns anyway, so the [[noreturn]]
  // promise holds either way.
  const DpiScopeGuard scope;
  weave_sv_fatal_(msg);
  std::abort();
}

}  // namespace port
}  // namespace weave

// ── DPI exports (called by the SV side) ────────────────────────────────────────

extern "C" void weave_start_() {
  const int done_ev = weave::detail::run_registered_test();
  if (done_ev >= 0) {
    weave_sv_set_root_done_ev_(done_ev);
  }
}

extern "C" int weave_test_status_() {
  return weave::detail::root_status();
}

// Named cross-language edges (include/weave/sv.hpp): the testbench asks for the id C++ registered
// under a name, and publishes the id it created itself. Declared to SystemVerilog in
// sv/weave/dpi.svh as imports, so they must keep C linkage and a trivially convertible signature (a
// DPI `string` argument arrives as a NUL-terminated const char*).
extern "C" int weave_sv_edge_id_(const char* name) {
  return weave::sv::detail::lookup_edge(name);
}

extern "C" void weave_sv_edge_bind_(const char* name, int ev_id) {
  weave::sv::detail::claim_edge(name, ev_id);
}

#endif  // WEAVE_BACKEND_SVDPI
