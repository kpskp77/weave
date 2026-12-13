# `<weave/barrier.hpp>` —— Barrier

[English](../../guide/barrier.md) | 简体中文

```cpp
class Barrier {
  explicit Barrier(std::size_t parties);    // parties >= 1，否则 std::invalid_argument
  std::size_t wait();                       // 阻塞；返回 [0, parties) 内的到达序号
  void abort();  void reset();              // 不挂起
  std::size_t parties() const noexcept;  std::size_t n_waiting() const noexcept;
  bool broken() const noexcept;
};
class BrokenBarrierError : std::runtime_error;
```

容易误读之处：没有 `async with barrier` 这种形式——需要序号就显式调 `wait()`。某个等待者被
取消时干净退出，不会打破 barrier。
