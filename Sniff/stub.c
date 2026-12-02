// DeveloperToolsSupport 空壳 + iOS 17 符号补丁。
//
// 这个 dylib 要解决两件事：
//
// 1) 充当 iOS 17.0 才有的 DeveloperToolsSupport.framework。
//    原包（pandaplayplus 1.5）用 iOS 26.5 SDK 编译，链接表里带了一条
//    /System/Library/Frameworks/DeveloperToolsSupport.framework/DeveloperToolsSupport，
//    iOS 16 的 dyld 找不到这个库，进程启动即被杀。
//    已核实主二进制里没有任何该框架的 mangled 符号引用，所以只需能被加载。
//    它在主二进制 LC_LOAD_DYLIB 列表里排第 16 位，这个序号很关键，
//    下面的 AppIntents 符号就靠把它改指到这里来解析。
//
// 2) 补 AppIntents 在 iOS 16 上缺失的两个符号：
//      _$s10AppIntents0A6IntentPAAE14isDiscoverableSbvgZ   (getter)
//      _$s10AppIntents0A6IntentP14isDiscoverableSbvgZTq    (protocol witness thunk)
//    AppIntent.isDiscoverable 是 iOS 17.0 引入的，语义是「该 Intent 是否可被系统发现」，
//    Swift 标准默认实现恒返回 true。iOS 16 的 AppIntents.framework 里没有这两个符号。
//
// 注意：主二进制是 two-level namespace，这两条 import 原本写死 lib_ordinal=6（AppIntents），
// dyld 只会去 AppIntents 里找，光在别的 dylib 里定义同名符号是无效的，
// 所以还要把主二进制 chained-fixups 里这两条的 lib_ordinal 从 6 改成 16。
//
// 两个符号 ABI 相同：(self) -> Bool，x0 传 Self，w0 返回 Bool。忽略入参，恒 true。

__attribute__((visibility("default"))) int dts_stub_marker = 0;

__asm__(
    ".section __TEXT,__text,regular,pure_instructions\n"
    ".p2align 2\n"
    ".globl _$s10AppIntents0A6IntentPAAE14isDiscoverableSbvgZ\n"
    "_$s10AppIntents0A6IntentPAAE14isDiscoverableSbvgZ:\n"
    "  mov w0, #1\n"
    "  ret\n"
    ".p2align 2\n"
    ".globl _$s10AppIntents0A6IntentP14isDiscoverableSbvgZTq\n"
    "_$s10AppIntents0A6IntentP14isDiscoverableSbvgZTq:\n"
    "  mov w0, #1\n"
    "  ret\n"
);
