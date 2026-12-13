# `<weave/debug.hpp>` —— 诊断与最后手段

[English](../../guide/debug.md) | 简体中文

```cpp
namespace debug {
  struct Waiter { int task_id; std::string task_name; int ev_id; duration blocked_for; };
  struct OwnerlessWaiter { std::string primitive; int ev_id; duration blocked_for; };
  struct Snapshot {
    std::vector<Waiter> waiters;
    std::vector<std::string> pending_tasks;
    std::vector<OwnerlessWaiter> ownerless_waiters;
  };
  Snapshot snapshot();
  std::vector<UnretrievedFailure> take_unretrieved_failures();
  void dump(const char* tag = "weave") noexcept;
}
[[noreturn]] void fatal(std::string_view why) noexcept;
```

容易误读之处：`debug` 里没有任何东西挂起或改状态，所以在失败的测试、done 回调、harness 链里
都能调。`fatal` 不是查询：它经后端的失败通道结束仿真，永不返回——只能在仿真代码里调用，不要
在静态初始化时或仿真结束后调用。
