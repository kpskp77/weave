# `<weave/locks.hpp>` —— Lock、LockGuard、Condition

[English](../../guide/locks.md) | 简体中文

```cpp
class Lock { void acquire(); void release(); bool locked() const noexcept; };
class LockGuard { explicit LockGuard(Lock&); ~LockGuard(); };
class Condition {
  void acquire(); void release(); bool locked() const noexcept; Lock& mutex() noexcept;
  void wait();                              // 要求持锁；返回前重新拿锁
  template <typename Pred> void wait_for(Pred pred);
  void notify(std::size_t n = 1); void notify_all();
};
```

容易误读之处：锁不记录持有者，也不可重入——同一任务第二次 `acquire()` 是在等自己释放。锁在
`release()` 内部就交接给队首，新来的人永远插不了队。`Condition::wait_for` 的谓词在持锁状态
下运行，不得阻塞。
