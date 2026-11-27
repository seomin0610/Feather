//
//  FairPlayDecrypt.h
//  DecryptHelper
//

#ifndef FAIRPLAY_DECRYPT_H
#define FAIRPLAY_DECRYPT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

int fp_decrypt_run(const char *binary_path,
                   const char *output_path,
                   char *error_out,
                   size_t error_out_size,
                   uint32_t *slices_out);

#ifdef __cplusplus
}
#endif

#endif
