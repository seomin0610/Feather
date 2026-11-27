//
//  FPDecrypt.h
//  Feather
//

#ifndef FPDecrypt_h
#define FPDecrypt_h

#include <stdint.h>
#include <stdbool.h>

typedef struct {
	uint32_t cryptoff;
	uint32_t cryptsize;
	uint32_t cryptid;
	uint32_t cpu_type;
	uint32_t cpu_subtype;
} FPSliceEncryptionInfo;

typedef struct {
	FPSliceEncryptionInfo *slices;
	uint32_t count;
} FPEncryptionInfo;

typedef enum {
	FPDecryptSuccess = 0,
	FPDecryptErrorOpenFailed,
	FPDecryptErrorStatFailed,
	FPDecryptErrorMmapFailed,
	FPDecryptErrorNotMachO,
	FPDecryptErrorNoEncryption,
	FPDecryptErrorMremapFailed,
	FPDecryptErrorWriteFailed,
	FPDecryptErrorEntropyUnchanged,
} FPDecryptError;

FPEncryptionInfo fp_parse_encryption_info(const char *path);
void fp_encryption_info_free(FPEncryptionInfo *info);

FPDecryptError fp_decrypt_macho(const char *path);

double fp_calculate_entropy(const uint8_t *data, size_t length);

const char *fp_decrypt_error_string(FPDecryptError err);

#endif
