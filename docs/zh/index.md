---
layout: home

hero:
  name: weave
  text: 面向 EDA 仿真的行为编排
  tagline: 一套 asyncio 形状的 C++ API，与 SystemVerilog、SystemC 并排运行，不架在它们之上。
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
    details: 同一时刻只有一个任务跑在 CPU 上，它只在 weave 阻塞点挂起。两个阻塞点之间的代码对其他任务不可打断，因此不需要加锁。
  - title: 取消是协作式的
    details: CancelledError 在下一个阻塞点注入。没有抢占，也不会把任务从调用中间杀掉。
  - title: 只谈仿真时间
    details: 时长是 int64 飞秒，时钟只增不减；超时交给内核自己的定时服务。
  - title: 两套后端，一套 API
    details: SVDPI 对接任意 IEEE 1800 仿真器，另有 SystemC；构建时选定，公共头文件不为后端分支。
---

## 从哪里开始

- [用户指南](/zh/user-guide)：先讲模型（任务、挂起、时间、取消），再交代全站用到的术语。
- [常见任务](/zh/guide/tasks)：第一个测试、并发、超时、传数据、互斥、会合、SV 边沿、完成顺序、
  取消、挂死诊断。
- [API 参考](/zh/guide/time)：每个公开头一页，给出签名，并点出契约里最容易被读错的那部分。
- [架构](/zh/architecture)与[后端](/zh/backends)：为什么这样实现，以及后端对核心承担什么。

总览、asyncio 对照表和构建说明都在仓库的 [README](https://github.com/kpskp77/weave) 里。
