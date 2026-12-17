#pragma once

// Internal entries for the named cross-language edges, called by the SVDPI backend's DPI exports
// weave_sv_edge_id_ / weave_sv_edge_bind_. Not a public API; only src/core and src/backend may
// use it.

namespace weave {
namespace sv {
namespace detail {

// The id registered for name, or -1 when neither side has created it yet; and the inverse, where
// the testbench publishes the id it created and marks the name as claimed. Both run in simulation
// code that cannot handle an exception: failures are swallowed (a lost claim only leaves bound()
// false).
int lookup_edge(const char* name) noexcept;
void claim_edge(const char* name, int ev_id) noexcept;

}  // namespace detail
}  // namespace sv
}  // namespace weave
