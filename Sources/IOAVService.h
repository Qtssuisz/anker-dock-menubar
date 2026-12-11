#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

// These IOKit symbols are private and may change across macOS releases.
CFTypeRef _Nullable IOAVServiceCreateWithService(CFAllocatorRef _Nullable, io_service_t)
    CF_RETURNS_RETAINED;
IOReturn IOAVServiceReadI2C(CFTypeRef _Nonnull, uint32_t, uint32_t, void * _Nullable, uint32_t);
IOReturn IOAVServiceWriteI2C(CFTypeRef _Nonnull, uint32_t, uint32_t, void * _Nullable, uint32_t);
