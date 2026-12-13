# `<weave/event.hpp>` —— Event 与 Pulse

[English](../../guide/event.md) | 简体中文

```cpp
class Event { void wait(); bool wait(duration); void set(); void clear() noexcept;
              bool is_set() const noexcept; };
class Pulse { void wait(); bool wait(duration); void fire();
              std::uint64_t generation() const noexcept; };
```

容易误读之处：`Event::set()` 先给等待者拍快照——紧接着的 `clear()` 不会把已唤醒的人收回去。
`Pulse::wait()` 永远看不到它之前发生的 fire，没有什么可“消费”。带时限的重载在被信号释放时返回
`true`，超时返回 `false`；非正时限根本不会挂起（已经置位的 `Event` 依旧回答 `true`）。任务在这里
被取消时仍然抛 `CancelledError`，绝不会返回 `false`。
