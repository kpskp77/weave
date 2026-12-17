---
layout: home

hero:
  name: weave
  text: A C++ behaviour orchestration layer for EDA simulation
  tagline: An asyncio-shaped C++ API on top of SV-DPI or SystemC.
  actions:
    - theme: brand
      text: Getting started
      link: /getting-started
    - theme: alt
      text: Concepts
      link: /concepts
    - theme: alt
      text: API reference
      link: /api/index
    - theme: alt
      text: GitHub
      link: https://github.com/kpskp77/weave

features:
  - title: One task is one simulation process
    details: Exactly one task runs at a CPU instant, and it suspends only at an in-weave blocking point. Code between two of them is atomic, so it needs no lock.
  - title: Cancellation is cooperative
    details: CancelledError is injected at the next in-weave blocking point. Nothing is preempted and no task is killed mid-call.
  - title: Based on simulation time, never host wall time
    details: Durations are int64 femtoseconds over simulation time that never runs backwards. Timeouts ride the kernel's own timer service.
  - title: Two backends, one API
    details: SVDPI for any IEEE 1800 simulator and SystemC, chosen at build time. The public headers never branch on it.
---

## Where to start

- [Getting started](/getting-started) — install, build, pick a backend, C++17.
- [Concepts](/concepts) — the model: tasks, suspension, time, cancellation, failures.
- [C++ ↔ asyncio](/asyncio) — the mapping table, the structural differences, the known deviations.
- [Recipes](/recipes) — first test, concurrency, timeouts, data passing, mutual exclusion,
  rendezvous, cross-language edges, completion order, cancellation, hang diagnosis.
- [API reference](/api/) — one page per public header, signatures plus the part of the
  contract most often misread.
- [Architecture](/architecture), [backends](/backends) and [positioning](/positioning) — why the
  implementation is shaped this way, what a backend owes the core, and what weave leaves to other
  tools.

The repository [README](https://github.com/kpskp77/weave) is the storefront: the pitch, a quick
start and the shortest install path.
