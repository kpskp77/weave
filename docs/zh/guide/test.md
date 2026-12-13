# `<weave/test.hpp>` + `<weave/sc.hpp>` —— 测试与启动

[English](../../guide/test.md) | 简体中文

```cpp
WEAVE_TEST(name) { /* 测试体 */ }      // 注册 name；按名字序串行运行
int weave::sc::run();                  // SystemC bootstrap，由 sc_main 调用
```

容易误读之处：测试体以根任务的身份运行——任务上下文和阻塞点的所有规则在它内部全部适用。
