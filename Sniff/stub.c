// DeveloperToolsSupport 空壳 + iOS 17 符号补丁。
//
// 这个 dylib 要解决两件事：
//
// 1) 充当 iOS 17.0 才有的 DeveloperToolsSupport.framework。
//    原包（pandaplayplus 1.5）用 iOS 26.5 SDK 编译，链接表里带了一条
//    /System/Library/Frameworks/DeveloperToolsSupport.framework/DeveloperToolsSupport，
//    iOS 16 的 dyld 找不到这个库，进程启动即被杀。
//    已核实主二进制里没有任何该框架的 mangled 符号引用，所以只需能被加载，
//    不需实现任何接口。
//
// 2) 补一个 AppIntents 在 iOS 16 上缺失的符号：
//      _$s10AppIntents0A6IntentPAAE14isDiscoverableSbvgZ
//    它对应 AppIntent.isDiscoverable 的默认实现 getter，iOS 17.0 引入，
//    语义是「该 Intent 是否可被系统发现」，Swift 标准实现恒返回 true。
//    iOS 16 的 AppIntents.framework 里没有这个符号，dyld 启动做非惰性绑定时
//    找不到，直接 abort_with_payload，崩溃日志 termination indicator 为
//    "Symbol missing"，进程在跑第一行业务代码之前就死了。
//
// 该符号是 Swift protocol extension 的静态派发方法，ABI 为 (self) -> Bool：
//   x0 传入 Self，w0 返回 Bool。这里忽略入参，恒返回 true。
//    函数体 4 条指令：mov w0, #1 ; ret

__attribute__((visibility("default"))) int dts_stub_marker = 0;

__asm__(
    ".section __TEXT,__text,regular,pure_instructions\n"
    ".p2align 2\n"
    ".globl _$s10AppIntents0A6IntentPAAE14isDiscoverableSbvgZ\n"
    "_$s10AppIntents0A6IntentPAAE14isDiscoverableSbvgZ:\n"
    "  mov w0, #1\n"
    "  ret\n"
);
