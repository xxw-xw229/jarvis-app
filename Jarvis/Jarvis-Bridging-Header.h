// 贾维斯桥接头：Swift 只通过这层调用 Rust 核心（core/ 静态库）。
// 头文件搜索路径在工程设置里指向 $(SRCROOT)/core/include。
#import "jarvis_core.h"
