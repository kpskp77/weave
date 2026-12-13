# `<weave/sv.hpp>` — cross-language edges

English | [简体中文](../zh/guide/sv.md)

```cpp
namespace sv {
  class Edge {
    explicit Edge(const char* name);
    void fire();  void wait();  bool wait(duration);
    bool bound() const noexcept;   // Testbench claimed the name? (false on SystemC)
  };
}
```

The subtle part: one name is one backend event for the whole run, and nothing is ever destroyed —
creating two `Edge`s from one name gives you one edge, which is the intended way to share it.
