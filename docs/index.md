---
layout: home

hero:
  name: weave
  text: Behaviour orchestration for EDA simulation
  tagline: An asyncio-shaped C++ API that runs beside SystemVerilog and SystemC, not on top of them.
  actions:
    - theme: brand
      text: Read the guide
      link: /user-guide
    - theme: alt
      text: API reference
      link: /guide/time
    - theme: alt
      text: GitHub
      link: https://github.com/kpskp77/weave

features:
  - title: One task is one simulation process
    details: Exactly one task runs at a CPU instant, and it suspends only at a weave blocking point. Code between two of them is atomic, so it needs no lock.
  - title: Cancellation is cooperative
    details: CancelledError is injected at the next blocking point. Nothing is preempted and no task is killed mid-call.
  - title: Simulation time, never wall clock
    details: Durations are int64 femtoseconds over a clock that never runs backwards. Timeouts ride the kernel's own timer service.
  - title: Two backends, one API
    details: SVDPI for any IEEE 1800 simulator and SystemC, chosen at build time. The public headers never branch on it.
---

## Where to start

- [User guide](/user-guide) — the model first (tasks, suspension, time, cancellation), then the
  terminology the rest of the documentation uses.
- [Recipes](/guide/tasks) — first test, concurrency, timeouts, data passing, mutual exclusion,
  rendezvous, SV edges, completion order, cancellation, hang diagnosis.
- [API reference](/guide/time) — one page per public header, signatures plus the part of the
  contract most often misread.
- [Architecture](/architecture) and [backends](/backends) — why the implementation is shaped this
  way, and what a backend owes the core.

The repository [README](https://github.com/kpskp77/weave) holds the overview, the asyncio mapping
table and the build instructions.
