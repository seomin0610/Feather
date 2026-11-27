//
//  UnicornShim.h
//  Feather
//

#ifndef UnicornShim_h
#define UnicornShim_h

#include <unicorn/unicorn.h>

uc_err feather_uc_hook_add(uc_engine *uc, uc_hook *hh, int type,
                           void *callback, void *user_data,
                           uint64_t begin, uint64_t end);

#endif
