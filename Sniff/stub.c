// DeveloperToolsSupport 空壳。
//
// 原由：1.5（pandaplayplus.ipa）用 iOS 26.5 SDK 编译，链接表里带了一条
// /System/Library/Frameworks/DeveloperToolsSupport.framework/DeveloperToolsSupport，
// 这个框架是 iOS 17.0 才有的。minos 虽写 16.0，但 iOS 16 的 dyld 找不到这个库，
// 进程一启动就被干掉：表现就是「能装、点开闪退」。
//
// 已核实：主二进制里除了 LC_LOAD_DYLIB 那条路径，没有任何该框架的符号引用
//（mangled 符号 0 个），说明它只是链接残留，运行时不会调用。
// 所以给一个能加载的空壳就够，不需要实现任何接口。

__attribute__((visibility("default"))) int dts_stub_marker = 0;
