//
//  UnicornShim.c
//  Feather
//

#include "UnicornShim.h"

uc_err feather_uc_hook_add(uc_engine *uc, uc_hook *hh, int type,
                           void *callback, void *user_data,
                           uint64_t begin, uint64_t end) {
    return uc_hook_add(uc, hh, type, callback, user_data, begin, end);
}
