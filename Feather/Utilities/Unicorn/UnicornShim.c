//
//  UnicornShim.c
//  Feather
//

#include <TargetConditionals.h>
#include "UnicornShim.h"

uc_err feather_uc_hook_add(uc_engine *uc, uc_hook *hh, int type,
                           void *callback, void *user_data,
                           uint64_t begin, uint64_t end) {
    return uc_hook_add(uc, hh, type, callback, user_data, begin, end);
}

#if TARGET_OS_MACCATALYST
uc_err uc_open(uc_arch arch, uc_mode mode, uc_engine **uc) {
    if (uc) *uc = NULL;
    return UC_ERR_ARCH;
}

uc_err uc_close(uc_engine *uc) {
    return UC_ERR_OK;
}

uc_err uc_reg_write(uc_engine *uc, int regid, const void *value) {
    return UC_ERR_ARCH;
}

uc_err uc_reg_read(uc_engine *uc, int regid, void *value) {
    return UC_ERR_ARCH;
}

uc_err uc_mem_write(uc_engine *uc, uint64_t address, const void *bytes, uint64_t size) {
    return UC_ERR_ARCH;
}

uc_err uc_mem_read(uc_engine *uc, uint64_t address, void *bytes, uint64_t size) {
    return UC_ERR_ARCH;
}

uc_err uc_mem_map(uc_engine *uc, uint64_t address, uint64_t size, uint32_t perms) {
    return UC_ERR_ARCH;
}

uc_err uc_emu_start(uc_engine *uc, uint64_t begin, uint64_t until, uint64_t timeout, size_t count) {
    return UC_ERR_ARCH;
}

uc_err uc_emu_stop(uc_engine *uc) {
    return UC_ERR_ARCH;
}

uc_err uc_hook_add(uc_engine *uc, uc_hook *hh, int type, void *callback,
                   void *user_data, uint64_t begin, uint64_t end, ...) {
    return UC_ERR_ARCH;
}

uc_err uc_hook_del(uc_engine *uc, uc_hook hh) {
    return UC_ERR_ARCH;
}
#endif
