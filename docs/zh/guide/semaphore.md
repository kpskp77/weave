# `<weave/semaphore.hpp>` —— Semaphore、BoundedSemaphore 及守卫

[English](../../guide/semaphore.md) | 简体中文

```cpp
class Semaphore { explicit Semaphore(std::size_t value = 1); acquire(); release(); locked(); };
class BoundedSemaphore { /* 同上，但超量 release 抛 std::logic_error */ };
class SemaphoreGuard / BoundedSemaphoreGuard { /* 作用域即持有许可的区间 */ };
```

容易误读之处：`release()` 从不挂起，也不需要配对的 `acquire()`（信号量不记录持有者）——
唯一例外是 `BoundedSemaphore`：计数一旦要超过构造时的上界就抛异常。
