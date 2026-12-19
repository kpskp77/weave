# Getting started

## Install the package

weave and every library it depends on are published as xmake packages in one repository,
[`kpskp77/xmake-repo`](https://github.com/kpskp77/xmake-repo):

| Package | What it provides | Pulled in by |
|---|---|---|
| `weave` | `include/weave/*.hpp` and `libweave.so` | you |
| `simlog` | the logger behind every diagnostic and the optional trace, stamped with simulation time | `weave` — a public link, so depending on weave is enough |
| `svdpi` | the SystemVerilog DPI-C headers | `weave` with `backend = "svdpi"` (the default) |
| `systemc` | the Accellera SystemC class library | `weave` with `backend = "systemc"` |

Add the repository globally:

```console
$ xrepo add-repo eda https://github.com/kpskp77/xmake-repo.git
```

or per project inside `xmake.lua`:

```lua
add_repositories("eda https://github.com/kpskp77/xmake-repo.git")
```

Then require weave; the `backend` config picks the kernel it is built against and pulls the matching
package in:

```lua
add_requires("weave 0.1.0", { configs = { backend = "svdpi" } })  -- or backend = "systemc"

target("my_test")
    set_languages("c++17")
    set_kind("shared")          -- SVDPI: the simulator loads the target with -sv_lib
    add_files("src/*.cpp")
    add_packages("weave")
```

`add_packages("weave")` supplies the include directories, the library itself and the transitive
links. Requirements: xmake >= 2.8, a C++17 compiler, and CMake, which the package recipes build
through.

Two things the package does not cover:

- **The SystemVerilog side of the SVDPI backend.** `sv/weave/weave_pkg.sv` ships with the weave
  source tree, not with the package (which installs headers and the library only): compile that
  file once next to your testbench, `import weave_pkg::*;` there, and call `weave_run(status)` to
  bootstrap the run. Its fragments are included as `weave/*.svh`, so the compile command adds
  `+incdir+<weave>/sv`; both recipe runners pass it. If your flow keeps the package in the same
  compilation unit as the testbench, that incdir also lets you write once
  `` `include "weave/weave_pkg.sv"``; do not also compile the package file separately in that flow.
- **The runtime library path.** `simlog` (and `systemc`) are shared, so anything that loads
  `libweave.so` — `simv` included — has to find them: start it through `xmake run`, which puts the
  package directories on `LD_LIBRARY_PATH`, or export those directories yourself.

Per-backend integration details, `sc_main` included: [backends](backends.md).

## Build this repository

```bash
just test-all     # self-checks: build each weave_smoke_* payload and run it
                  # through xmake run, once per backend
just example-all  # example regression, both backends
```

The two have different responsibilities and neither is optional: the assertion bodies in `tests/`
and the programs in `examples/` are never compiled into each other's payloads; examples are built
the way a user would use the library (public headers only, linking `libweave.so`, genuinely
crossing the DSO boundary). Artifacts land in `build/<plat>/<arch>/<mode>/`; without VCS/IES the
SVDPI runner script prints SKIP and returns 0 (equivalent to a compile-only check).

Run payloads only through `xmake run` — it injects the package `LD_LIBRARY_PATH`; running `simv` or
a payload directly leaves the loader without the package directories unless you export them
yourself.

## Pick a backend

| Macro | Backend | Bootstrap entry | Status |
|---|---|---|---|
| `WEAVE_BACKEND_SVDPI` (default) | SystemVerilog DPI (VCS/IES/Xcelium) | `extern "C" void weave_start_()`, called from the `weave_run` task in sv/weave/run.svh | Verified on a real VCS kernel (weave_smoke_svdpi_vcs; auto-SKIPs without VCS) |
| `WEAVE_BACKEND_SYSTEMC` | SystemC (xmake-repo 3.0.2) | `int weave::sc::run()`, called from sc_main | Verified on a real kernel (weave_smoke_sc) |

Switching:

```bash
xmake f --backend=systemc && xmake   # default is svdpi
```

Manual builds: just define the corresponding macro; with no macro defined,
`src/core/config.hpp` defaults to SVDPI. Selection is compile-time only: one adapter is compiled
into the library, the public headers never branch on it.

## Language standard

The whole repository uses **C++17 as the minimum standard** (`set_languages("c++17")` in
`xmake.lua` is the only switch): the library itself is built as C++17, and its public capabilities
must be complete under C++17. **Newer standards are supported as well** — callers may choose
`-std=c++20` / `c++23` / `c++2c` for their own translation units, and the public headers are
verified to compile cleanly under C++17/20/23.

- **17 is complete**: no public header treats any C++20+ feature as required
  (`CancelledError::msg()` is a `std::optional<std::string_view>`, the `wait` timeout is a
  `std::optional<duration>`).
- **Newer standards work too**: the public headers avoid constructs whose meaning changes by
  standard version or that are deprecated/removed, so bumping `-std=` introduces no warnings and no
  behavioural change.
- **Not using C++20 coroutines is a design decision, not a standard limitation**: suspension is
  carried by the simulation kernel, independently of the standard version.

## Next

- [Concepts](concepts.md) — what a task is, where suspension happens, how cancellation lands.
- [C++ ↔ asyncio](asyncio.md) — the full mapping table and the five structural differences.
- [Recipes](recipes.md) — a first test, concurrency, timeouts, data passing, hang diagnosis.
- [Architecture](architecture.md) — why the implementation is shaped this way.
