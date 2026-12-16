# Semaphore

**Header:** `<weave/semaphore.hpp>`

`Semaphore` is a counting permit. `acquire()` takes one and suspends while none is available;
`release()` returns one. `BoundedSemaphore` additionally refuses a release that would push the count
above its construction value. This catches an **over-release** — a `release()` with no matching
`acquire()` — that a plain semaphore silently accepts by letting the count grow. Both are one-to-one
with `asyncio.Semaphore` and `asyncio.BoundedSemaphore`.

## At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Semaphore(count = 1)` | no | — | — |
| `acquire()` | while count is 0 | yes | `CancelledError` |
| `release()` | no | — | never throws |
| `locked()` | no | — | never throws |
| `SemaphoreGuard(Semaphore&)` | only if `acquire()` must wait | yes | `CancelledError` |
| `BoundedSemaphore(count = 1)` | no | — | — |
| `BoundedSemaphore::release()` | no | — | `std::logic_error` over the bound |
| `BoundedSemaphoreGuard(BoundedSemaphore&)` | only if `acquire()` must wait | yes | `CancelledError` |

## `Semaphore`

```cpp
class Semaphore {
 public:
  explicit Semaphore(std::size_t value = 1);

  void acquire();
  void release();

  [[nodiscard]] bool locked() const noexcept;
};
```

`value` is the initial number of free permits. `acquire()` is non-suspending while permits remain:
it decrements and returns without yielding. Only when the count reaches zero does it queue, in FIFO
order. `release()` increments the count and hands the permit to the head waiter inside the same
non-suspending call; when waiters exist the count stays at zero and `locked()` remains `true`, because
the permit has already been promised. `release()` always succeeds — there is no "over-release" check
on the plain semaphore.

`locked()` answers "would `acquire()` suspend right now?", i.e. it is `true` exactly when no permit
is free.

The semaphore has **no owner**: any task may acquire or release a permit, just as `Lock` does not
record which task holds it. That is what lets a semaphore act as a signal (one task releases, another
acquires). Use `Lock` for a binary critical section (at most one task at a time) and `Semaphore` for
a permit count. Neither checks that the releaser acquired the permit; pairing is the caller's
responsibility, and a scoped guard binds release to a scope, not to a task.

### Cancellation

A waiter cancelled while queued is unlinked and throws `CancelledError`; it never receives a permit.
A waiter cancelled **after** it was granted the permit re-wakes the next waiter of the semaphore
before propagating, so the permit is not stranded. Cancellation never changes the permit count.

## `SemaphoreGuard`

```cpp
class SemaphoreGuard {
 public:
  explicit SemaphoreGuard(Semaphore& sem);
  ~SemaphoreGuard();

  SemaphoreGuard(const SemaphoreGuard&) = delete;
  SemaphoreGuard& operator=(const SemaphoreGuard&) = delete;
};
```

The guard acquires in its constructor and releases in its destructor, so scope exit always returns
the permit, including on an exception. If the constructor's `acquire()` is cancelled, the guard is
never constructed and the destructor never runs — no double release. A guard must not outlive its
semaphore.

## `BoundedSemaphore`

```cpp
class BoundedSemaphore {
 public:
  explicit BoundedSemaphore(std::size_t value = 1);

  void acquire();
  void release();

  [[nodiscard]] bool locked() const noexcept;
};
```

Same protocol as `Semaphore`, with one extra rule: the count may never exceed the value passed to
the constructor, and `release()` throws `std::logic_error` before changing anything if it would. The
check happens before the increment, so a failed release leaves the count intact.

Use `BoundedSemaphore` when a release without a matching acquire is a logic bug (it usually is when
the semaphore guards a fixed pool). Use `Semaphore` when releases are intentionally unbalanced, for
example a completion signal where the initial count is zero and every task releases once.

```cpp
class BoundedSemaphoreGuard {
 public:
  explicit BoundedSemaphoreGuard(BoundedSemaphore& sem);
  ~BoundedSemaphoreGuard();

  BoundedSemaphoreGuard(const BoundedSemaphoreGuard&) = delete;
  BoundedSemaphoreGuard& operator=(const BoundedSemaphoreGuard&) = delete;
};
```

The guard holds its own copy of the handle (the handle shares the semaphore), so it does not depend
on the lifetime of the caller's handle. It pairs strictly with `acquire`: more destructions than
constructions end in `release()` throwing `std::logic_error`, and because the destructor is
`noexcept`, that terminates. A guard that is constructed successfully always releases.

## Example: a one-slot hand-off

```cpp
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(semaphore_demo) {
  Semaphore slots(1);  // one free slot
  Semaphore items(0);  // nothing produced yet
  int seen = 0;

  Task producer = create_task("producer", [&] {
    for (int i = 0; i < 3; ++i) {
      slots.acquire();   // waits until the consumer frees a slot
      items.release();
    }
  });

  Task consumer = create_task("consumer", [&] {
    for (int i = 0; i < 3; ++i) {
      items.acquire();   // waits for a produced item
      ++seen;
      slots.release();   // free the slot for the producer
    }
  });

  producer.await();
  consumer.await();

  if (seen != 3) throw std::logic_error("semaphore_demo: wrong item count");
  if (!slots.locked()) throw std::logic_error("semaphore_demo: permit leaked");
}
```

`items` starts at zero, so the consumer parks in `items.acquire()` immediately. The producer takes
the single slot, releases `items`, and the consumer takes over. Because every acquire has a matching
release, the final `slots.locked()` check proves the permits returned to a consistent state.

A guard makes the release exception-safe:

```cpp
Semaphore pool(4);

WEAVE_TEST(guard_demo) {
  SemaphoreGuard permit(pool);
  // ... use one of the four resources ...
}  // release even if the body throws
```

## Example: catching an over-release

```cpp
WEAVE_TEST(bounded_semaphore_demo) {
  BoundedSemaphore sem(1);

  sem.acquire();    // count 0
  sem.release();    // count 1, exactly at the bound

  try {
    sem.release();  // one release too many
    throw std::logic_error("bounded_semaphore_demo: over-release accepted");
  } catch (const std::logic_error&) {
    // expected: the bound rejected the release and the count stayed at one
  }
}
```

A `BoundedSemaphoreGuard` is the exception-safe form:

```cpp
BoundedSemaphore pool(4);

WEAVE_TEST(bounded_guard_demo) {
  BoundedSemaphoreGuard permit(pool);
  // ... use one of the four resources ...
}  // release even if the body throws
```

## Failures

| Operation | Condition | Result |
|---|---|---|
| `acquire` | cancelled while queued | `CancelledError`; permit not taken |
| `release` | plain semaphore | never fails |
| `release` | bounded, count already at bound | `std::logic_error`; count unchanged |

## Related

- [Lock](locks.md) — binary mutual exclusion, no owner either, same FIFO hand-off.
- [Queue](queue.md) — bounded capacity with the same queueing engine.
- [Concepts: there are no locks](../concepts.md#handles-share-they-do-not-copy).
