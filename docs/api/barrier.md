# Barrier

**Header:** `<weave/barrier.hpp>`

`Barrier` is a rendezvous point for a fixed number of parties, set by the constructor argument
`parties`. Each party calls `wait()`; the first `parties - 1` arrivals block, and the
`parties`-th arrival lets the whole batch return at once. Every party receives a distinct arrival
index in `[0, parties)` — index 0 is the first to arrive, the last arrival gets `parties - 1`. A
coordinator can therefore be chosen by index (commonly 0, or the `parties - 1` arrival that trips
the barrier) instead of by a shared flag.

The barrier is reusable: each batch that meets and is released is one generation. The semantics
match `asyncio.Barrier`, including the four states (filling, draining, resetting, broken).

## At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Barrier(parties)` | no | — | `std::invalid_argument` when `parties == 0` |
| `wait()` | until the generation trips | yes | `BrokenBarrierError`, `CancelledError` |
| `abort()` | no | — | never throws |
| `reset()` | no | — | never throws |
| `parties()` | no | — | never throws |
| `n_waiting()` | no | — | never throws |
| `broken()` | no | — | never throws |

## Declaration

```cpp
class BrokenBarrierError : public std::runtime_error {
 public:
  explicit BrokenBarrierError(const char* what_arg);
  ~BrokenBarrierError() override;
};

class Barrier {
 public:
  explicit Barrier(std::size_t parties);

  std::size_t wait();
  void abort();
  void reset();

  [[nodiscard]] std::size_t parties() const noexcept;
  [[nodiscard]] std::size_t n_waiting() const noexcept;
  [[nodiscard]] bool broken() const noexcept;
};
```

`Barrier(0)` throws `std::invalid_argument`; a barrier needs at least one party. Copies of a
`Barrier` share the same barrier (handle semantics, like `Event` and `Lock`).

## `wait()`

The call registers the arrival, increments `n_waiting()`, and suspends unless it is the
`parties`-th arrival. The call that trips the barrier releases every party in the generation
(`notify_all`-equivalent), and each returns its own index: the first arrival returns `0`, the last
returns `parties - 1`. All parties return in the same simulation instant; there is no ordering
between their continuations beyond the index they received.

Once the last party of a generation has left, the barrier is filling again.
An arrival in that drain window waits first and then joins the **next** generation, so two
generations never overlap.

`wait()` is the only call here that reaches an in-weave blocking point. `abort()`, `reset()` and the state queries never suspend.

### Cancellation

A party cancelled while waiting leaves the barrier. The generation bookkeeping and the drain gate
stay consistent: the barrier is neither broken nor corrupted, and the remaining parties keep
waiting. This follows asyncio rather than `threading.Barrier`, which breaks the barrier on a
cancelled party. Releasing the remaining parties is the caller's job — `abort()` or `reset()`. A
cancelled party has no index; it never returns from `wait()`.

## `abort()` and `reset()`

`abort()` puts the barrier into the broken state:

- parties currently waiting throw `BrokenBarrierError`;
- every later `wait()` throws `BrokenBarrierError`, no matter when it is called;
- `n_waiting()` drops to 0;
- the state is sticky — only `reset()` clears it.

`reset()` returns the barrier to the empty filling state:

- parties inside at that moment throw `BrokenBarrierError`;
- once the last of them has left, the barrier is filling again and reusable;
- on an idle or broken barrier it is a no-op that clears the broken state.

Both are plain non-suspending functions, even though asyncio spells them `async def`: the internal
critical sections never suspend (only the release wait reaches an in-weave blocking point, and the condition
variable drops the lock across it), and with one active process per instant the internal lock is
never contended.

## Example: arrival indexes and reuse

```cpp
#include <algorithm>
#include <vector>

#include <array>
#include <cstddef>
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(barrier_demo) {
  constexpr std::size_t parties = 3;
  Barrier barrier(parties);
  std::array<std::size_t, parties> index{};
  std::vector<Task> task;
  task.reserve(parties);

  for (std::size_t i = 0; i < parties; ++i) {
    task.push_back(create_task("party", [&, i] { index[i] = barrier.wait(); }));
  }
  for (auto& t : task) t.await();

  // The indexes are a permutation of [0, parties).
  std::array<bool, parties> seen{};
  for (std::size_t i : index) {
    if (i >= parties || seen[i]) throw std::logic_error("barrier_demo: duplicate index");
    seen[i] = true;
  }
  if (barrier.broken()) throw std::logic_error("barrier_demo: barrier left broken");
  if (barrier.n_waiting() != 0) throw std::logic_error("barrier_demo: parties still waiting");

  // The same barrier serves a second generation.
  task.clear();
  for (std::size_t i = 0; i < parties; ++i) {
    task.push_back(create_task("party", [&, i] { index[i] = barrier.wait(); }));
  }
  for (auto& t : task) t.await();
  if (barrier.broken()) throw std::logic_error("barrier_demo: second generation broke");
  if (barrier.n_waiting() != 0) {
    throw std::logic_error("barrier_demo: second generation did not trip");
  }
}
```

Every party receives a distinct index. The party that receives `parties - 1` tripped the
generation; which party does the post-barrier work is the application's choice, not something the
barrier decides.

## Example: abort releases everyone

Do not introduce a shared flag for this. Order the abort with an `Event`: one party parks in
`wait()`, the driving task waits for a "parked" event, then calls `abort()`:

```cpp
WEAVE_TEST(barrier_abort_demo) {
  Barrier barrier(2);
  Event parked;

  Task party = create_task("party", [&] {
    parked.set();          // about to block
    try {
      barrier.wait();      // aborted by the driver
      throw std::logic_error("abort_demo: barrier did not break");
    } catch (const BrokenBarrierError&) {
      // expected
    }
  });

  parked.wait();           // the party has entered wait() (event ordering)
  barrier.abort();
  party.await();
  if (!barrier.broken()) throw std::logic_error("abort_demo: missing broken state");
}
```

## Failures

| Operation | Condition | Result |
|---|---|---|
| `Barrier(parties)` | `parties == 0` | `std::invalid_argument` |
| `wait()` | barrier broken, or broken/reset while waiting | `BrokenBarrierError` |
| `wait()` | waiting party cancelled | `CancelledError`; barrier neither broken nor corrupted |
| `abort()` / `reset()` | any state | never throw |

## Related

- [Condition](locks.md#condition) — guards the barrier state and carries the release wakeups.
- [Event](event.md) — the wakeup primitive `Condition` uses to release waiting parties.
- [Combinators](sync.md) — `TaskGroup` for the common "wait for all parties" shape.
- [Concepts: event delivery has three shapes](../concepts.md#events-come-in-three-flavours).
