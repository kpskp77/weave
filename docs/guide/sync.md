# `<weave/sync.hpp>` — combinators

English | [简体中文](../zh/guide/sync.md)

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
class ExceptionGroup : public std::exception { /* exceptions() in completion order */ };
```

The subtle part, per combinator:

- `gather` (default) rethrows the first failure **without** cancelling siblings; cancelling
  siblings on failure is `TaskGroup`'s semantics.
- `wait_for` on timeout (or when its caller is cancelled) cancels the task **and waits for it to
  land** before throwing — nothing keeps running behind your back.
- `shield` protects against combinators that cancel child tasks; a plain `await()` never
  propagates cancellation into the awaited task anyway.
- `TaskGroup::wait()` wraps every child failure — even a single one — in an `ExceptionGroup`.
