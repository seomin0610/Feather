//
//  MachOUtils.h
//  Feather
//
//  Created by samara on 12.06.2025.
//

@import Darwin;
@import Foundation;
@import MachO;

NSString *LCPatchMachOFixupARM64eSlice(const char *path);
NSString *LCPatchMachOForSDK26(const char *path);
NSData *LCGetMachOEntitlements(const char *path);

typedef struct {
	uint32_t cryptoff;
	uint32_t cryptsize;
	uint32_t cryptid;
	uint32_t cputype;
	uint32_t cpusubtype;
} LCEncryptionSliceInfo;

typedef struct {
	LCEncryptionSliceInfo *slices;
	uint32_t count;
} LCEncryptionInfo;

BOOL LCMachOIsEncrypted(const char *path);
LCEncryptionInfo LCMachOGetEncryptionInfo(const char *path);
void LCEncryptionInfoFree(LCEncryptionInfo *info);
