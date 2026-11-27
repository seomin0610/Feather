//
//  FPDecrypt.c
//  Feather
//

#include "FPDecrypt.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <math.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <mach-o/loader.h>
#include <mach-o/fat.h>
#include <mach/mach.h>

#ifndef SYS_mremap_encrypted
#define SYS_mremap_encrypted 489
#endif

static int _mremap_encrypted(void *addr, size_t len, uint32_t cryptid, uint32_t cputype, uint32_t cpusubtype) {
	return syscall(SYS_mremap_encrypted, addr, len, cryptid, cputype, cpusubtype);
}

double fp_calculate_entropy(const uint8_t *data, size_t length) {
	if (length == 0) return 0.0;

	uint64_t counts[256] = {0};
	for (size_t i = 0; i < length; i++) {
		counts[data[i]]++;
	}

	double entropy = 0.0;
	for (int i = 0; i < 256; i++) {
		if (counts[i] == 0) continue;
		double p = (double)counts[i] / (double)length;
		entropy -= p * log2(p);
	}
	return entropy;
}

const char *fp_decrypt_error_string(FPDecryptError err) {
	switch (err) {
		case FPDecryptSuccess:              return "success";
		case FPDecryptErrorOpenFailed:      return "failed to open file";
		case FPDecryptErrorStatFailed:      return "failed to stat file";
		case FPDecryptErrorMmapFailed:      return "failed to mmap file";
		case FPDecryptErrorNotMachO:        return "not a valid Mach-O binary";
		case FPDecryptErrorNoEncryption:    return "no encryption info found";
		case FPDecryptErrorMremapFailed:    return "mremap_encrypted failed";
		case FPDecryptErrorWriteFailed:     return "failed to write decrypted data";
		case FPDecryptErrorEntropyUnchanged: return "entropy unchanged after decryption";
	}
	return "unknown error";
}

static bool _parse_slice_encryption(uint8_t *base, size_t size, uint32_t cputype, uint32_t cpusubtype, FPSliceEncryptionInfo *out) {
	if (size < sizeof(struct mach_header_64)) return false;

	struct mach_header_64 *header = (struct mach_header_64 *)base;
	if (header->magic != MH_MAGIC_64) return false;
	if (header->sizeofcmds > size - sizeof(struct mach_header_64)) return false;

	size_t offset = sizeof(struct mach_header_64);
	size_t end = offset + header->sizeofcmds;

	for (uint32_t i = 0; i < header->ncmds; i++) {
		if (offset >= end) break;
		struct load_command *cmd = (struct load_command *)(base + offset);
		if (cmd->cmdsize < sizeof(struct load_command) || offset + cmd->cmdsize > end) break;

		if (cmd->cmd == LC_ENCRYPTION_INFO_64 && cmd->cmdsize >= sizeof(struct encryption_info_command_64)) {
			struct encryption_info_command_64 *enc = (struct encryption_info_command_64 *)cmd;
			if (out) {
				out->cryptoff = enc->cryptoff;
				out->cryptsize = enc->cryptsize;
				out->cryptid = enc->cryptid;
				out->cpu_type = cputype;
				out->cpu_subtype = cpusubtype;
			}
			return true;
		}

		if (cmd->cmd == LC_ENCRYPTION_INFO && cmd->cmdsize >= sizeof(struct encryption_info_command)) {
			struct encryption_info_command *enc = (struct encryption_info_command *)cmd;
			if (out) {
				out->cryptoff = enc->cryptoff;
				out->cryptsize = enc->cryptsize;
				out->cryptid = enc->cryptid;
				out->cpu_type = cputype;
				out->cpu_subtype = cpusubtype;
			}
			return true;
		}

		offset += cmd->cmdsize;
	}
	return false;
}

FPEncryptionInfo fp_parse_encryption_info(const char *path) {
	FPEncryptionInfo result = {NULL, 0};

	int fd = open(path, O_RDONLY);
	if (fd < 0) return result;

	struct stat s = {0};
	if (fstat(fd, &s) != 0 || s.st_size < (off_t)sizeof(uint32_t)) {
		close(fd);
		return result;
	}

	size_t fileSize = (size_t)s.st_size;
	uint8_t *map = mmap(NULL, fileSize, PROT_READ, MAP_PRIVATE, fd, 0);
	if (map == MAP_FAILED) {
		close(fd);
		return result;
	}

	uint32_t capacity = 4;
	result.slices = calloc(capacity, sizeof(FPSliceEncryptionInfo));
	if (!result.slices) goto done;

	uint32_t magic = *(uint32_t *)map;

	if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
		bool swap = (magic == FAT_CIGAM);
		struct fat_header *fat = (struct fat_header *)map;
		uint32_t nfat = swap ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;

		for (uint32_t i = 0; i < nfat; i++) {
			size_t needed = sizeof(struct fat_header) + (i + 1) * sizeof(struct fat_arch);
			if (needed > fileSize) break;

			struct fat_arch *arch = (struct fat_arch *)(map + sizeof(struct fat_header)) + i;
			uint32_t off = swap ? OSSwapInt32(arch->offset) : arch->offset;
			uint32_t len = swap ? OSSwapInt32(arch->size) : arch->size;
			uint32_t cputype = swap ? OSSwapInt32(arch->cputype) : arch->cputype;
			uint32_t cpusubtype = swap ? OSSwapInt32(arch->cpusubtype) : arch->cpusubtype;

			if (off > fileSize || len > fileSize - off) continue;

			FPSliceEncryptionInfo info = {0};
			if (_parse_slice_encryption(map + off, len, cputype, cpusubtype, &info)) {
				if (result.count >= capacity) {
					capacity *= 2;
					FPSliceEncryptionInfo *tmp = realloc(result.slices, capacity * sizeof(FPSliceEncryptionInfo));
					if (!tmp) break;
					result.slices = tmp;
				}
				result.slices[result.count++] = info;
			}
		}
	} else if (magic == MH_MAGIC_64) {
		struct mach_header_64 *header = (struct mach_header_64 *)map;
		FPSliceEncryptionInfo info = {0};
		if (_parse_slice_encryption(map, fileSize, header->cputype, header->cpusubtype, &info)) {
			result.slices[result.count++] = info;
		}
	}

done:
	munmap(map, fileSize);
	close(fd);
	return result;
}

void fp_encryption_info_free(FPEncryptionInfo *info) {
	if (info && info->slices) {
		free(info->slices);
		info->slices = NULL;
		info->count = 0;
	}
}

static FPDecryptError _decrypt_slice(const char *path, uint8_t *base, size_t sliceOffset, size_t sliceSize, uint32_t cputype, uint32_t cpusubtype) {
	FPSliceEncryptionInfo info = {0};
	if (!_parse_slice_encryption(base, sliceSize, cputype, cpusubtype, &info)) {
		return FPDecryptErrorNoEncryption;
	}

	if (info.cryptid == 0) {
		return FPDecryptSuccess;
	}

	if ((size_t)(info.cryptoff + info.cryptsize) > sliceSize) {
		return FPDecryptErrorNotMachO;
	}

	uint8_t *cryptBase = base + info.cryptoff;
	double entropyBefore = fp_calculate_entropy(cryptBase, info.cryptsize);

	int ret = _mremap_encrypted(cryptBase, info.cryptsize, info.cryptid, cputype, cpusubtype);
	if (ret != 0) {
		return FPDecryptErrorMremapFailed;
	}

	double entropyAfter = fp_calculate_entropy(cryptBase, info.cryptsize);

	if (fabs(entropyAfter - entropyBefore) < 0.01 && entropyBefore > 7.9) {
		return FPDecryptErrorEntropyUnchanged;
	}

	int fd = open(path, O_RDWR);
	if (fd < 0) {
		return FPDecryptErrorWriteFailed;
	}

	ssize_t written = pwrite(fd, cryptBase, info.cryptsize, sliceOffset + info.cryptoff);
	if (written != (ssize_t)info.cryptsize) {
		close(fd);
		return FPDecryptErrorWriteFailed;
	}

	struct mach_header_64 *header = (struct mach_header_64 *)base;
	size_t offset = sizeof(struct mach_header_64);
	size_t end = offset + header->sizeofcmds;

	for (uint32_t i = 0; i < header->ncmds; i++) {
		if (offset >= end) break;
		struct load_command *cmd = (struct load_command *)(base + offset);
		if (cmd->cmdsize < sizeof(struct load_command) || offset + cmd->cmdsize > end) break;

		if (cmd->cmd == LC_ENCRYPTION_INFO_64 && cmd->cmdsize >= sizeof(struct encryption_info_command_64)) {
			uint32_t zero = 0;
			pwrite(fd, &zero, sizeof(zero), sliceOffset + offset + offsetof(struct encryption_info_command_64, cryptid));
			break;
		}

		if (cmd->cmd == LC_ENCRYPTION_INFO && cmd->cmdsize >= sizeof(struct encryption_info_command)) {
			uint32_t zero = 0;
			pwrite(fd, &zero, sizeof(zero), sliceOffset + offset + offsetof(struct encryption_info_command, cryptid));
			break;
		}

		offset += cmd->cmdsize;
	}

	close(fd);
	return FPDecryptSuccess;
}

FPDecryptError fp_decrypt_macho(const char *path) {
	int fd = open(path, O_RDONLY);
	if (fd < 0) return FPDecryptErrorOpenFailed;

	struct stat s = {0};
	if (fstat(fd, &s) != 0) {
		close(fd);
		return FPDecryptErrorStatFailed;
	}

	size_t fileSize = (size_t)s.st_size;
	uint8_t *map = mmap(NULL, fileSize, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
	close(fd);
	if (map == MAP_FAILED) return FPDecryptErrorMmapFailed;

	FPDecryptError result = FPDecryptErrorNoEncryption;
	uint32_t magic = *(uint32_t *)map;

	if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
		bool swap = (magic == FAT_CIGAM);
		struct fat_header *fat = (struct fat_header *)map;
		uint32_t nfat = swap ? OSSwapInt32(fat->nfat_arch) : fat->nfat_arch;

		for (uint32_t i = 0; i < nfat; i++) {
			size_t needed = sizeof(struct fat_header) + (i + 1) * sizeof(struct fat_arch);
			if (needed > fileSize) break;

			struct fat_arch *arch = (struct fat_arch *)(map + sizeof(struct fat_header)) + i;
			uint32_t off = swap ? OSSwapInt32(arch->offset) : arch->offset;
			uint32_t len = swap ? OSSwapInt32(arch->size) : arch->size;
			uint32_t cputype = swap ? OSSwapInt32(arch->cputype) : arch->cputype;
			uint32_t cpusubtype = swap ? OSSwapInt32(arch->cpusubtype) : arch->cpusubtype;

			if (off > fileSize || len > fileSize - off) continue;

			FPDecryptError sliceResult = _decrypt_slice(path, map + off, off, len, cputype, cpusubtype);
			if (sliceResult == FPDecryptSuccess) {
				result = FPDecryptSuccess;
			} else if (sliceResult != FPDecryptErrorNoEncryption && result != FPDecryptSuccess) {
				result = sliceResult;
			}
		}
	} else if (magic == MH_MAGIC_64) {
		struct mach_header_64 *header = (struct mach_header_64 *)map;
		result = _decrypt_slice(path, map, 0, fileSize, header->cputype, header->cpusubtype);
	} else {
		result = FPDecryptErrorNotMachO;
	}

	munmap(map, fileSize);
	return result;
}
