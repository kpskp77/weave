# `<weave/locks.hpp>` — Lock, LockGuard, Condition

English | [简体中文](../zh/guide/locks.md)

```cpp
class Lock { void acquire(); void release(); bool locked() const noexcept; };
class LockGuard { explicit LockGuard(Lock&); ~LockGuard(); };
class Condition {
  void acquire(); void release(); bool locked() const noexcept; Lock& mutex() noexcept;
  void wait();                              // Requires the lock; re-acquires before returning
  template <typename Pred> void wait_for(Pred pred);
  void notify(std::size_t n = 1); void notify_all();
};
```

The subtle part: the lock records no owner and is not reentrant — a second `acquire()` from the
same task waits for itself. Hand-off to the queue head happens inside `release()`, so a newcomer
never jumps the queue. `Condition::wait_for`'s predicate runs with the lock held and must not
block.
