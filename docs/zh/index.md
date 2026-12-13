---
layout: home

hero:
  name: weave
  text: EDA 仿真的 C++ 行为编排层
  tagline: 以 asyncio 为参考的 C++ API，构建在 SV-DPI 或 SystemC 之上。
  actions:
    - theme: brand
      text: 阅读指南
      link: /zh/user-guide
    - theme: alt
      text: API 参考
      link: /zh/guide/time
    - theme: alt
      text: GitHub
      link: https://github.com/kpskp77/weave

features:
  - title: 一个任务就是一个仿真进程
    details: 任一 CPU 时刻只有一个任务在跑，而且它只在 weave 的阻塞点挂起。两个阻塞点之间的代码对其他任务而言是原子的，所以不需要加锁。
  - title: 取消是协作式的
    details: CancelledError 在下一个阻塞点注入。没有抢占，也不会在调用中途杀掉任务。
  - title: 基于仿真时间，而不是系统时间
    details: 时长是 int64 的飞秒，时间只增不减；超时由内核自带的定时服务负责。
  - title: 两套后端，一套 API
    details: SVDPI 对接任意 IEEE 1800 仿真器，另有 SystemC；后端在构建时选定，公共头文件看不到后端差异。
---

## 从哪里开始

- [用户指南](/zh/user-guide)：先讲模型（任务、挂起、时间、取消），再讲其余文档用到的术语。
- [常见任务](/zh/guide/tasks)：第一个测试、并发、超时、任务之间传数据、共享状态、会合、SV 边沿、
  完成顺序、取消、挂死诊断。
- [API 参考](/zh/guide/time)：每个公开头文件一页，列出签名，并点出契约里最容易被误读的部分。
- [架构](/zh/architecture)与[后端](/zh/backends)：实现为什么是这个形状，以及后端对核心负有哪些义务。

总览、asyncio 对照表和构建说明见仓库的 [README](https://github.com/kpskp77/weave/blob/main/README_zh.md)。
