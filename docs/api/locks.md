# Lock

**Header:** `<weave/locks.hpp>`

`Lock` is a non-reentrant mutex with FIFO hand-off, `LockGuard` is its scoped form, and `Condition`
is a condition variable built on top. They correspond to `asyncio.Lock`, `async with lock:` and
`asyncio.Condition`. All three are value handles: copies share the same underlying object.

## At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Lock()` | no | — | — |
| `Lock::acquire()` | queued | yes | `CancelledError` |
| `Lock::release()` | no | — | `std::logic_error` when not held |
| `Lock::locked()` | no | — | never throws |
| `LockGuard(Lock&)` | queued, if held | yes | `CancelledError` (nothing becomes held) |
| `~LockGuard()` | no | — | misuse terminates |
| `Condition()` / `Condition(Lock)` | no | — | — |
| `Condition::acquire()` | same as `Lock::acquire` | yes | `CancelledError` |
| `Condition::release()` | no | — | `std::logic_error` when not held |
| `Condition::locked()` | no | — | never throws |
| `Condition::mutex()` | no | — | never throws |
| `Condition::wait()` | yes | yes | `std::logic_error` when unlocked; `CancelledError` |
| `Condition::wait_for(pred)` | yes, until `pred()` | yes | same as `wait()` |
| `Condition::notify(n)` / `notify_all()` | no | — | `std::logic_error` when unlocked |

## `Lock`

```cpp
class Lock {
 public:
  Lock();

  void acquire();
  void release();
  bool locked() const noexcept;
};
```

### Acquisition

`acquire()` takes a free lock **immediately**: no suspension, no yield, so a test for
"already held?" can be written as `if (!lock.locked()) lock.acquire();` without changing scheduling.
When the lock is held, the caller queues on a one-shot `Event`; that queueing is the only blocking
point, and a cancellation armed while queued is delivered there as `CancelledError`. In that case
the caller does **not** own the lock.

### Fairness and hand-off

Waiters are served in arrival order. `release()` does not merely unlock: it hands ownership to the
queue head **inside the same non-suspending call**, with `locked()` staying true across the hand-off.
There is no "released but not yet taken" window, and a newly arriving `acquire()` cannot barge ahead
of an already-queued waiter.

If the head waiter is cancelled after the lock was handed to it, the core transfers ownership to the
next waiter; the lock is never lost to a cancellation. `release()` called while the lock is not held
throws `std::logic_error` before mutating anything.

### Ownership

As in asyncio, the lock has **no owner**: it does not record which task holds it, does not check
that the releaser is the holder, and is not reentrant. Acquiring it twice from the same task makes
the task wait for its own release — a self-deadlock that the deadlock report will show as a wait
edge to itself. Any task may release a lock held by another; this is a raw mutex, not an ownership
token.

## `LockGuard`

```cpp
class LockGuard {
 public:
  explicit LockGuard(Lock& lock);
  ~LockGuard();

  LockGuard(const LockGuard&) = delete;
  LockGuard& operator=(const LockGuard&) = delete;
};
```

The C++ counterpart of `async with lock:`: construction calls `acquire()` and holds its own copy of
the handle; destruction calls `release()`. The destructor neither throws nor suspends. If
`acquire()` throws `CancelledError`, construction fails and the guard does not exist, so nothing is
released. A cancellation during stack unwinding releases through the destructor, exactly like
leaving the `async with` block.

Misuse — for example calling `release()` manually and then destroying the guard — destroys an
unlocked lock through a `noexcept` destructor and **terminates** the process. Do not mix manual
release with a guard.

## `Condition`

```cpp
class Condition {
 public:
  Condition();
  explicit Condition(Lock lock);

  void acquire();
  void release();
  bool locked() const noexcept;
  Lock& mutex() noexcept;

  void wait();
  template <typename Pred>
  void wait_for(Pred pred);
  void notify(std::size_t n = 1);
  void notify_all();
};
```

A condition variable bound to a lock. `acquire()`, `release()` and `locked()` delegate to the
underlying lock, so `LockGuard guard(cond.mutex())` is the scoped way to enter the critical section.
`Condition()` creates a fresh lock; `Condition(Lock)` reuses an existing one, matching
`asyncio.Condition(lock)`. As with `Lock`, "held" is a single flag, not an owner check: `wait()` and
`notify*()` test `locked()` only.

### The predicate protocol

`Condition` stores no predicate. The predicate is the caller's expression over state the bound lock
protects, and `wait()` is what lets another task change that state while the waiter sleeps:

- Dropping the lock is required, or the task that sets the predicate true could never enter the
  critical section to change it and notify.
- Enqueuing **before** dropping it, with no suspension in between, closes the window in which a
  `notify()` could fire after the predicate was checked false but before the waiter was queued; a
  notification in that window would be lost.
- Re-acquiring the lock before returning restores the invariant that the predicate is evaluated with
  the lock held.
- The lock-held requirement on `notify*()` makes "change the predicate and notify" one critical
  section, so the lost-wakeup window in the previous point cannot open from the notifier's side.
- A notification is only a hint that the predicate may now be true. `wait()` can return after
  another waiter already consumed the state, so bare `wait()` callers must re-check in a loop;
  `wait_for(pred)` is that loop.

### `wait()`

Requires the lock to be held; otherwise `std::logic_error`. The call is one atomic sequence:

1. enqueue on the condition,
2. **drop the underlying lock**,
3. block until notified,
4. **re-acquire the lock before returning**.

So the invariant "the critical section is held again when `wait()` returns" holds, and the
predicate can be re-checked safely. The wake-up does not guarantee the predicate is true.

Cancellation while waiting is not allowed to leak the lock: the waiter is unlinked from the
condition queue, the lock is re-acquired, and only then is `CancelledError` thrown. Catch it with
the lock held, as asyncio 3.13+ requires. If `notify()` has already dequeued the waiter when the
cancellation is delivered, that release is consumed by the cancelled waiter (no other waiter
receives it), and the lock is still re-acquired before `CancelledError` propagates.

### `wait_for(pred)`

```cpp
template <typename Pred>
void wait_for(Pred pred);
```

`while (!pred()) wait();` — the predicate runs with the lock held, so it must not block. Calling
`sleep()`, `Queue::get()` or an inner `wait()` from the predicate self-deadlocks. The predicate must
be callable as `pred()` and boolean-testable through `!`; anything else is a compile-time error with
a named `static_assert` diagnostic, not a template backtrace.

The lock is held when `wait_for` returns. A spurious notification simply causes another predicate
evaluation, never a false return.

### `notify` / `notify_all`

Both require the lock to be held (`std::logic_error` otherwise). `notify(n)` wakes at most the first
`n` waiters in FIFO order; `notify_all()` wakes every waiter. Waking is only a **release**: the woken
waiters still re-acquire the lock through the lock's own FIFO queue, and `notify` does not transfer
the lock. `notify(0)` wakes nobody and is legal; notifying with no waiters is a no-op. `notify*()`
does not check the predicate — the caller changes the protected state and notifies under the same
lock hold, and the woken waiter re-checks on its way out of `wait()`.

## Example

```cpp
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(lock_demo) {
  Lock lock;
  int counter = 0;

  Task writer = create_task("writer", [&] {
    LockGuard guard(lock);
    counter = 41;
  });

  Task reader = create_task("reader", [&] {
    LockGuard guard(lock);
    counter += 1;
  });

  writer.await();
  reader.await();

  if (counter != 42) throw std::logic_error("lock_demo: update lost");
}
```

A condition variable turns a flag into a waitable predicate:

```cpp
Condition ready;
bool done = false;

Task producer = create_task("producer", [&] {
  {
    LockGuard guard(ready.mutex());
    done = true;
    ready.notify();
  }
});

Task consumer = create_task("consumer", [&] {
  LockGuard guard(ready.mutex());
  ready.wait_for([&] { return done; });
  // the lock is held again here
});

consumer.await();
producer.await();
```

`wait_for` returns only after `done` is observed true with the lock held; a wake-up that reaches the
consumer while another task consumed the state first sends it back to `wait()`, not past the call.

## Failures

| Operation | Condition | Result |
|---|---|---|
| `Lock::release()` | lock not held | `std::logic_error` |
| `Lock::acquire()` | cancelled while queued | `CancelledError`; lock not held |
| `LockGuard` construction | cancelled while acquiring | `CancelledError`; no guard, nothing held |
| `~LockGuard()` | guard's lock was released manually | `std::terminate` |
| `Condition::wait()` | underlying lock not held | `std::logic_error` |
| `Condition::wait()` | cancelled while waiting | lock re-acquired, then `CancelledError` |
| `Condition::notify*()` | underlying lock not held | `std::logic_error` |
| `Condition::wait_for` | predicate blocks | self-deadlock; see [diagnostics](debug.md) |

## Related

- [Semaphore](semaphore.md) — counting permits and the bounded variant.
- [Event](event.md) — the one-shot wait underneath every queue.
- [Combinators](sync.md) — `TaskGroup` and task-level synchronisation.
- [Concepts: handoff and barging](../concepts.md#handoff-and-barging).
