# Weave

English | [简体中文](README_zh.md)

A **behaviour orchestration layer** between C++ test logic and EDA simulation kernels. The API is
modelled after Python asyncio, but does not use C++20 coroutines — blocking semantics are carried
entirely by the backend: every task runs in a simulation process context (an SV process or a
SystemC SC_THREAD), and `sleep`/`wait` freeze the whole C++ call stack through a backend
blocking point.

From that one premise: exactly one task runs at a CPU instant, code between two blocking points is
atomic so it needs no lock, cancellation is cooperative and never kills a process, and time is
simulation time. The asyncio correspondence, the four structural differences and the known
deviations live on one page: [C++ ↔ asyncio](docs/asyncio.md).

Weave orchestrates behaviour only. DUT signal access, bus drivers and monitors, UVM components,
transactions and coverage, TLM modelling and the kernel itself stay with SystemVerilog/UVM/SystemC;
[positioning](docs/positioning.md) lists the boundaries.

## Quick start

```cpp
#include <weave/weave.hpp>
using namespace weave;
using namespace weave::literals;

WEAVE_TEST(my_test) {
    Event ev;
    auto t1 = create_task("producer", [&] { sleep(100_ns); ev.set(); });
    auto t2 = create_task("consumer", [&] { ev.wait(); /* ... */ });
    wait_for(t1, 1_us);          // On timeout cancels the task and throws weave::TimeoutError
    gather(t1, t2);
}
```

## Install

weave and its dependencies are xmake packages in
[`kpskp77/xmake-repo`](https://github.com/kpskp77/xmake-repo). Register the repository once — globally with:

```console
xrepo add-repo eda https://github.com/kpskp77/xmake-repo.git
```

or per project inside `xmake.lua`:

```lua
add_repositories("eda https://github.com/kpskp77/xmake-repo.git")

add_requires("weave 0.1.0", { configs = { backend = "svdpi" } })  -- or backend = "systemc"

target("my_test")
    set_languages("c++17")
    set_kind("shared")          -- SVDPI: the simulator loads the target with -sv_lib
    add_files("src/*.cpp")
    add_packages("weave")
```

Requires xmake >= 2.8, a C++17 compiler and CMake (the package recipes build through it). Three
things the package does not do for you: the SystemVerilog side of the SVDPI boundary ships with the
source tree rather than the package, `libweave.so` needs its shared dependencies on the loader path,
and the testbench has to call the bootstrap entry point. All of it, plus building this repository
from source, is in [getting started](docs/getting-started.md).

## Documentation

Rendered as a site: <https://kpskp77.github.io/weave/>.

| Page | What it answers |
|---|---|
| [getting started](docs/getting-started.md) | install, build, run, switch backends, C++17 |
| [concepts](docs/concepts.md) | the model: tasks, blocking points, time, cancellation, failures |
| [C++ ↔ asyncio](docs/asyncio.md) | the full mapping table, model differences, known deviations |
| [recipes](docs/recipes.md) | first test, concurrency, timeouts, data passing, hang diagnosis |
| [API reference](docs/api/index.md) | one page per public header, in include order |
| [architecture](docs/architecture.md) | why the implementation is shaped this way |
| [backends](docs/backends.md) | DPI protocol, SystemC integration, ABI notes |
| [positioning](docs/positioning.md) | what weave does not provide, and the limits you will hit |

## Build and run

```bash
just test-all     # self-checks: build smoke payloads, run each weave_smoke_* via xmake run, once per backend
just example-all  # example regression, both backends
```

Neither is optional: the assertion bodies in `tests/` and the programs in `examples/` are never
compiled into each other's payloads, and examples are built the way a user would use the library
(public headers only, linking `libweave.so`, genuinely crossing the DSO boundary). Artifacts land in
`build/<plat>/<arch>/<mode>/`; without VCS/IES the SVDPI runner prints SKIP and returns 0
(equivalent to a compile-only check). Backend switching and the SystemC entry point:
[backends](docs/backends.md).

## Directory layout

```
include/weave/    Public API: weave.hpp (umbrella) + time/task/event/locks/semaphore/barrier/queue/
                  sync/debug/sv/test[/sc]
src/core/         Backend-agnostic core + port.hpp backend contract + config.hpp (internal macro)
src/backend/      Backend adapters (exactly one, selected by macro): svdpi.cpp (default) / systemc.cpp
sv/               SVDPI backend protocol, SV side (event table, three-legged wait, spawn)
examples/         Per-domain demos (tasks/time/events/locks/semaphores/barriers/queues/sync) + one
                  end-to-end case (just example-all regression)
tests/            Semantic self-check assertion bodies + the VCS runner script (tests/run-eda.sh)
                  with its SV testbench top (just test-all regression)
docs/             Site source (getting-started, concepts, asyncio, recipes, architecture,
                  backends, positioning, api/: one page per public header); zh/ mirrors it
                  in Chinese;
                  .vitepress/ holds the site build (just docs-build)
README.md         Repository overview (this file)
README_zh.md      Its Chinese twin; READMEs are not site pages
```

The library and its public headers are **C++17**: 17 is complete (no public header requires a
C++20+ feature), newer standards work for your own translation units, and not using coroutines is a
design decision rather than a standard limitation. Details:
[getting started](docs/getting-started.md#language-standard).
