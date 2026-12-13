# `<weave/task.hpp>` — tasks

English | [简体中文](../zh/guide/task.md)

```cpp
class Task {
  void await();                 // FAILED rethrows; CANCELLED throws CancelledError
  void cancel(std::string msg = {}) const;
  bool done() const;  bool cancelled() const;  bool valid() const noexcept;
  int id() const noexcept;      // Stable, never recycled; -1 when invalid
  const std::string& get_name() const;
};
std::optional<Task> current_task() noexcept;
Task create_task(std::string name, std::function<void()> body);
void sleep(duration t);
struct CancelledError { /* not a std::exception */ };
```

The subtle part: `create_task` only schedules — the body first runs after your next blocking point,
so state you set up after `create_task` but before suspending is already visible to the child.
