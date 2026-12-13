# `<weave/test.hpp>` + `<weave/sc.hpp>` — tests and bootstrap

English | [简体中文](../zh/guide/test.md)

```cpp
WEAVE_TEST(name) { /* body */ }        // Registers name; run serially in name order
int weave::sc::run();                  // SystemC bootstrap, called from sc_main
```

The subtle part: a test body runs as the root task — every rule about task contexts and blocking
points applies inside it.
