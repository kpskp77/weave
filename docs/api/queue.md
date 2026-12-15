# Queue

**Header:** `<weave/queue.hpp>`

`Queue<T>` is a bounded or unbounded FIFO; `LifoQueue<T>` and `PriorityQueue<T>` differ only in the
order items are handed out. Their semantics are one-to-one with `asyncio.Queue`, `LifoQueue` and
`PriorityQueue`, including `shutdown()` from Python 3.13. All three are aliases over one engine, so
bounds, waiter fairness, cancellation transfer, `join()` accounting and shutdown behave identically.

## At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Queue<T>(maxsize = 0)` | no | — | — |
| `put(T)` | queued while full | yes | `QueueShutDown`, `CancelledError` |
| `put_nowait(T)` | no | — | `QueueFull`, `QueueShutDown` |
| `get()` | queued while empty | yes | `QueueShutDown`, `CancelledError` |
| `get_nowait()` | no | — | `QueueEmpty`, `QueueShutDown` |
| `qsize()` / `empty()` / `full()` / `maxsize()` | no | — | never throw |
| `task_done()` | no | — | `std::logic_error` when over-called |
| `join()` | queued until settled | yes | `CancelledError` |
| `shutdown(immediate = false)` | no | — | never throws |

## Construction and the three flavours

```cpp
template <typename T> using Queue         = detail::QueueBase<T, detail::FifoStore<T>>;
template <typename T> using LifoQueue     = detail::QueueBase<T, detail::LifoStore<T>>;
template <typename T> using PriorityQueue = detail::QueueBase<T, detail::PriorityStore<T>>;

template <typename T, typename Store>
class QueueBase {
 public:
  explicit QueueBase(std::size_t maxsize = 0);

  void put(T item);
  void put_nowait(T item);
  [[nodiscard]] T get();
  [[nodiscard]] T get_nowait();

  [[nodiscard]] std::size_t qsize() const noexcept;
  [[nodiscard]] bool empty() const noexcept;
  [[nodiscard]] bool full() const noexcept;
  [[nodiscard]] std::size_t maxsize() const noexcept;

  void task_done();
  void join();
  void shutdown(bool immediate = false);
};
```

`maxsize == 0` means **unbounded** (`full()` is then always `false`). A positive `maxsize` is a hard
capacity: `put` waits once `qsize()` reaches it. `LifoQueue` pops the most recently pushed item;
`PriorityQueue` pops the smallest, using `std::greater<T>`, so `T` must be orderable. A queue is a
value handle: copying it shares the queue, and different flavours are different types (a
`PriorityQueue<int>` cannot be passed where a `Queue<int>` is expected).

## Blocking and non-blocking forms

`put` appends **synchronously** while there is room — no suspension, no yield — and queues only when
the queue is full. `get` pops synchronously while an item is available and queues only when the
queue is empty. In both cases the queueing is the sole blocking point, so a cancellation armed while
queued is delivered there as `CancelledError`.

`put_nowait` / `get_nowait` never suspend and report the same conditions as exceptions:

| Call | Condition | Result |
|---|---|---|
| `put_nowait` | queue full | `QueueFull` |
| `put_nowait` | queue shut down | `QueueShutDown` (takes precedence over fullness) |
| `get_nowait` | queue empty | `QueueEmpty` |
| `get_nowait` | queue empty and shut down | `QueueShutDown` (takes precedence) |

Waiters of one direction queue in FIFO order, and wake order follows that queue: `put`/`get`
signals the head waiter first. Waking is not a reservation, though — the **store is the source of
truth**. Before a woken waiter is resumed and re-checks the store, a caller that did not need to
queue can take the item or occupy the slot synchronously (barging); a woken waiter that finds the
store changed queues again at the tail. This is exactly asyncio's behaviour: FIFO governs wake
order, not delivery, and the re-check loop makes the outcome correct either way.

## Cancellation and delivery

A cancellation is never allowed to lose an item or a slot:

- cancelled while still queued — the waiter is unlinked and nothing was ever assigned to it;
- cancellation and a wakeup in the same instant (the cancel leg wins) — the store is untouched, so
  no item or slot is lost; the cancelled waiter re-wakes the next waiter of its own side, so a
  stranded item or freed slot always finds a taker;
- a cancelled delivery never counts toward `task_done`.

## `task_done()` and `join()`

`task_done()` marks one item that was previously gotten as fully processed. When the last
outstanding item is marked, every blocked `join()` is released. Calling it more times than items
were put throws `std::logic_error`; the failure happens before the counter underflows. `join()`
returns immediately when nothing is pending and **never** throws `QueueShutDown`.

The counter is per queue, not per consumer: if three tasks each get one item, three `task_done()`
calls are required. A consumer that gets an item and then fails must still call `task_done()` in a
scope guard if the producer is waiting on `join()`.

## `shutdown()`

`shutdown()` closes the queue to further puts and winds it down:

- every later `put` / `put_nowait` raises `QueueShutDown`, whether or not there is room;
- `get` / `get_nowait` **keep draining** the items already queued; a shut-down queue is wound down,
  not discarded. Once it is empty, they raise `QueueShutDown`;
- all blocked getters and putters are woken; a woken getter re-checks the store, takes a
  remaining item if one is present, and raises `QueueShutDown` only once the queue is empty,
  while a woken putter raises `QueueShutDown` because a shut-down queue accepts no further puts;
- `immediate=true` drains the queued items at once **in retrieval order** and settles the join
  accounting (each drained item cancels one outstanding unit), so `join()` cannot hang on items
  nobody will consume;
- `task_done()` remains valid after shutdown, to settle items already delivered;
- the call is idempotent and never suspends.

Shutdown is the clean way to end a producer/consumer pipeline: the producer calls
`shutdown()` when it is finished, and each consumer's `get()` loop ends with `QueueShutDown` once
the queue drains. Do not use a sentinel value for this; `QueueShutDown` cannot be confused with a
real item.

## Example

```cpp
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(queue_demo) {
  Queue<int> q(2);  // bounded: the third put would wait

  q.put(1);
  q.put_nowait(2);

  try {
    q.put_nowait(3);
    throw std::logic_error("queue_demo: bounded queue accepted a third item");
  } catch (const QueueFull&) {
    // expected
  }

  if (q.qsize() != 2 || !q.full()) throw std::logic_error("queue_demo: wrong size");

  q.shutdown();  // no more puts; drain what is queued

  if (q.get() != 1) throw std::logic_error("queue_demo: FIFO order broken");
  q.task_done();
  if (q.get() != 2) throw std::logic_error("queue_demo: FIFO order broken");
  q.task_done();

  try {
    (void)q.get();
    throw std::logic_error("queue_demo: drained shut-down queue returned an item");
  } catch (const QueueShutDown&) {
    // expected
  }

  q.join();  // every put item was gotten and marked
}
```

A producer/consumer pair uses the blocking forms; the event ordering proves the consumer was parked
before the producer's first put, so no item is lost:

```cpp
Queue<int> q;          // unbounded
Event consumer_ready;

Task consumer = create_task("consumer", [&] {
  consumer_ready.set();
  try {
    for (;;) {
      int v = q.get();
      // ... process v ...
      q.task_done();
    }
  } catch (const QueueShutDown&) {
    // the producer finished and the queue is drained
  }
});

consumer_ready.wait();  // the consumer is parked in get() by now
q.put(1);
q.shutdown();
consumer.await();
q.join();
```

## Failures

| Operation | Condition | Result |
|---|---|---|
| `put` | queue shut down (before or after queueing) | `QueueShutDown` |
| `put` | cancelled while queued | `CancelledError`; item not appended |
| `put_nowait` | queue full | `QueueFull` |
| `put_nowait` | queue shut down | `QueueShutDown` |
| `get` | queue empty and shut down | `QueueShutDown` |
| `get` | cancelled while queued | `CancelledError`; no item taken |
| `get_nowait` | queue empty | `QueueEmpty` |
| `get_nowait` | queue empty and shut down | `QueueShutDown` |
| `task_done` | more calls than items put | `std::logic_error` |
| `join` | cancelled while waiting | `CancelledError`; accounting untouched |

A copy or move of `T` that throws propagates out of `put`/`get`; the queue keeps its previous state.

## Related

- [Semaphore](semaphore.md) — the same FIFO hand-off idea for counting permits.
- [Event](event.md) — the one-shot signal each queued caller waits on.
- [Combinators](sync.md) — joining producers and consumers at task level.
- [Concepts: handles share](../concepts.md#handles-share-they-do-not-copy).
