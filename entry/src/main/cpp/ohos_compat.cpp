// OHOS 兼容垫片：补鸿蒙 libc 缺失的 GNU 扩展符号。
//
// pthread_setaffinity_np：candle-core 0.11.1（0.27.0 新增的 AI/SAM2 推理依赖）
// 在 src/utils.rs 的 rayon start_handler 中调用 libc::pthread_setaffinity_np 给工作线程绑核。
// 鸿蒙 libc（musl 系）不导出该符号（aarch64/x86_64 两 ABI llvm-nm -D 均确认缺失），
// 但导出标准 POSIX 的 sched_setaffinity；缺它会在链接 libeffectcraft.so 时报
// "undefined symbol: pthread_setaffinity_np"（0.27.0 打包实测）。
//
// 实现取 sched_setaffinity(pid=0)＝绑定调用线程自身（Linux 内核标准语义）。
// candle 的唯一调用点就是 pthread_setaffinity_np(pthread_self(), ...)——绑自己，且返回值被
// `let _ =` 丢弃（纯性能优化，不影响正确性），故无需把 pthread_t 映射回内核 tid：
// OHOS 头文件对 pthread_t 暴露了两种互斥表示（bits/alltypes.h：C++ 下 unsigned long、
// C 下 struct __pthread*），直接转发 thread 参数反而有把指针当 pid 误伤其它进程的风险。
#include <sched.h>
#include <stddef.h>

extern "C" int pthread_setaffinity_np(unsigned long thread, size_t cpusetsize, const cpu_set_t *cpuset) {
    (void)thread;  // 见文件头注释：不依赖 OHOS pthread_t 的具体表示，直接绑调用线程自身
    return sched_setaffinity(0, cpusetsize, const_cast<cpu_set_t *>(cpuset));
}