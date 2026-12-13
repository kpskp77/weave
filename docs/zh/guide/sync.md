# `<weave/sync.hpp>` —— 组合子

[English](../../guide/sync.md) | 简体中文

```cpp
template <typename... Ts> void gather(Ts&&... tasks);
std::vector<std::exception_ptr> gather(std::initializer_list<Task>, return_exceptions_t);
void wait_for(const Task& task, duration timeout);
void timeout(std::function<void()> body, duration limit);
WaitResult wait(std::initializer_list<Task>, ReturnWhen = ALL_COMPLETED,
                std::optional<duration> timeout = std::nullopt);
Task shield(Task& inner);
AsCompleted as_completed(std::initializer_list<Task>);   // .pending() / .next()
class TaskGroup { Task create_task(...); void cancel(std::string msg = {}); void wait(); };
struct TimeoutError : std::exception;
class ExceptionGroup : public std::exception { /* exceptions() 按完成顺序 */ };
```

每个组合子各有一处容易误读：

- `gather`（默认形式）重抛第一个失败，**不**取消兄弟任务；失败时取消兄弟任务是 `TaskGroup`
  的语义。
- `wait_for` 超时（或调用方被取消）时，先取消任务并**等它落地**再抛出——你身后不会有东西
  继续运行。
- `shield` 防的是会取消子任务的组合子；普通的 `await()` 本来就不会把取消传给被等任务。
- `TaskGroup::wait()` 把每个子任务的失败都包进 `ExceptionGroup`——哪怕只有一个失败。
