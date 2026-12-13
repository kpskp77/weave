# `<weave/semaphore.hpp>` — Semaphore, BoundedSemaphore, guards

English | [简体中文](../zh/guide/semaphore.md)

```cpp
class Semaphore { explicit Semaphore(std::size_t value = 1); acquire(); release(); locked(); };
class BoundedSemaphore { /* same, but over-release throws std::logic_error */ };
class SemaphoreGuard / BoundedSemaphoreGuard { /* scope = held permit */ };
```

The subtle part: `release()` never suspends and needs no matching `acquire()` (semaphores record
no owner) — except that `BoundedSemaphore` throws once the count would pass the constructor's
bound.
