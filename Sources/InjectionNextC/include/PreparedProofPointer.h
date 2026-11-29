#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
#include <dlfcn.h>
#include <time.h>
#include <objc/runtime.h>
#include <ptrauth.h>

// Introspection only: normalize a runtime-provided IMP for equality, mapped
// image range checks and dladdr. Never call this stripped pointer. The compiler
// owns the architecture-specific representation; do not mask address bits.
static inline uintptr_t SwiftSimPreparedIMPAddress(IMP _Nonnull implementation) {
    return (uintptr_t)ptrauth_strip(implementation, ptrauth_key_function_pointer);
}


typedef struct {
    uintptr_t first;
    uintptr_t limit;
} SwiftSimPreparedCodeRange;

typedef void (*SwiftSimPreparedMethodVisitor)(
    const char * _Nonnull className, const char * _Nonnull selector,
    void * _Nonnull context);

// Scan native pointers without Objective-C or Swift ownership bridging. Reject
// unknown coverage and keep exact dladdr checks for implementation addresses in
// the loaded image's executable ranges.
static inline const char * _Nullable SwiftSimPreparedScanMethods(
    const SwiftSimPreparedCodeRange * _Nonnull ranges, size_t rangeCount,
    const void * _Nonnull imageBase, SwiftSimPreparedMethodVisitor _Nonnull visit,
    void * _Nonnull context) {
    unsigned classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (!classes) return "class-list-unavailable";
    if (classCount > 250000) {
        free(classes);
        return "class-limit";
    }
    const uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + UINT64_C(4000000000);
    size_t methodTotal = 0;
    const char *failure = NULL;
    for (unsigned index = 0; index < classCount && !failure; index++) {
        if ((index & 127) == 0 && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) > deadline) {
            failure = "deadline";
            break;
        }
        Class type = classes[index];
        Class metaclass = object_getClass(type);
        if (!metaclass) {
            failure = "metaclass-unavailable";
            break;
        }
        for (int meta = 0; meta < 2 && !failure; meta++) {
            unsigned methodCount = 0;
            Method *methods = class_copyMethodList(meta ? metaclass : type, &methodCount);
            if (!methods) continue;
            methodTotal += methodCount;
            if (methodTotal > 5000000) failure = "method-limit";
            for (unsigned methodIndex = 0; methodIndex < methodCount && !failure; methodIndex++) {
                if ((methodIndex & 4095) == 4095 && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) > deadline) {
                    failure = "deadline";
                    break;
                }
                Method method = methods[methodIndex];
                uintptr_t address = SwiftSimPreparedIMPAddress(method_getImplementation(method));
                for (size_t range = 0; range < rangeCount; range++) {
                    if (address < ranges[range].first || address >= ranges[range].limit) continue;
                    Dl_info info;
                    if (dladdr((const void *)address, &info) && info.dli_fbase == imageBase) {
                        if (meta) failure = "undeclared-class-method";
                        else visit(class_getName(type), sel_getName(method_getName(method)), context);
                    }
                    break;
                }
            }
            free(methods);
        }
    }
    free(classes);
    if (!failure && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) > deadline) failure = "deadline";
    return failure;
}
