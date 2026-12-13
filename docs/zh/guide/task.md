# `<weave/task.hpp>` —— 任务

[English](../../guide/task.md) | 简体中文

```cpp
class Task {
  void await();                 // FAILED 重抛；CANCELLED 抛 CancelledError
  void cancel(std::string msg = {}) const;
  bool done() const;  bool cancelled() const;  bool valid() const noexcept;
  int id() const noexcept;      // 稳定、不复用；无效句柄为 -1
  const std::string& get_name() const;
};
std::optional<Task> current_task() noexcept;
Task create_task(std::string name, std::function<void()> body);
void sleep(duration t);
struct CancelledError { /* 不是 std::exception */ };
```

容易误读之处：`create_task` 只调度——body 在你下一个阻塞点之后才开始跑，所以你在
`create_task` 之后、挂起之前写下的状态，子任务已经能看到。
