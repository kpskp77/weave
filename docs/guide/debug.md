# `<weave/debug.hpp>` — diagnostics and the last resort

English | [简体中文](../zh/guide/debug.md)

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

The subtle part: nothing in `debug` suspends or mutates, so it is callable from failing tests, done
callbacks and the harness chain. `fatal` is not a query: it ends the run through the backend's
failure channel and never returns — call it only from simulation code, never during static
initialisation or after the run stopped.
