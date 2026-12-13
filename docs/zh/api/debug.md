# Diagnostics

```cpp
// <weave/debug.hpp>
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

## 排查挂死

死锁永远不会自己超时，所以最终手段是 `weave::debug`：`debug::snapshot()` 返回任务等待图——每个还活着
的任务阻塞在哪个后端事件上、已经等了多久（**仿真**时间）；`debug::dump(tag)` 把它交给 simlog
（`weave.debug`，info 级）逐行打印：每个任务一行，每个无主等待也一行（testbench 进程、`sc_main` 或
非任务的 `SC_THREAD` 卡在叶子等待里——它们没有任务身份，所以单独列出）。两者都不挂起、也不改状态，
因此从 done 回调或 harness 链里也能调用；dump 与 core trace 共用同一条输出流、同一个仿真时间戳和
同一个 `SIMLOG_LEVEL` 开关（`SIMLOG_LEVEL="weave*=debug"` 可打开生命周期 trace）。快照能把挂死描述
清楚，但**不能**证明存在环（谁都可以 `set()` 一个 `Event`，“该由谁唤醒它”没有任何地方记录）。详见
[架构](../architecture.md#死锁诊断只诊断-core-看得见的边)。

## 主动结束运行

当快照已经把问题说清，或者测试自己的重试循环收敛不了时，用 `weave::fatal(why)` 结束运行。它走的是
core 自身违例的同一条路径：`weave: fatal: <why> (task N '<name>')` 经 simlog 打出、dump 等待图、
刷 sink，最后由后端的失败通道终止。不要改用别的办法：`throw` 可能被调用方上层或组合子里的 `catch`
接住，留下的运行只是“看起来慢”——而且因为没有任何任务进入 FAILED，最后还会显示通过；
`std::abort()` 不刷 sink，也进不了仿真器自己的 transcript；`$fatal` / `SC_REPORT_FATAL` 与后端
绑定，可移植的测试代码不加 `#ifdef` 就用不了。
