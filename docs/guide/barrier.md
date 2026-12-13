# `<weave/barrier.hpp>` — Barrier

English | [简体中文](../zh/guide/barrier.md)

```cpp
class Barrier {
  explicit Barrier(std::size_t parties);    // parties >= 1, else std::invalid_argument
  std::size_t wait();                       // Blocks; returns the arrival index in [0, parties)
  void abort();  void reset();              // Non-suspending
  std::size_t parties() const noexcept;  std::size_t n_waiting() const noexcept;
  bool broken() const noexcept;
};
class BrokenBarrierError : std::runtime_error;
```

The subtle part: there is no `async with barrier` counterpart — call `wait()` explicitly when you
need the index. A cancelled waiter leaves cleanly without breaking the barrier.
