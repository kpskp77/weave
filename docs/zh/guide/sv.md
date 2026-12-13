# `<weave/sv.hpp>` —— 跨语言边沿

[English](../../guide/sv.md) | 简体中文

```cpp
namespace sv {
  class Edge {
    explicit Edge(const char* name);
    void fire();  void wait();  bool wait(duration);
    bool bound() const noexcept;   // testbench 认领该名字了吗？（SystemC 下恒 false）
  };
}
```

容易误读之处：一个名字在整个仿真里就是一个后端事件，而且永不销毁——用同一个名字建两个
`Edge`，得到的还是同一条边沿，这正是共享它的标准做法。
