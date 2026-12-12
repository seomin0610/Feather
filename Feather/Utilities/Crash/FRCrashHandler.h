//
//  FRCrashHandler.h
//  Feather
//

#ifndef FRCrashHandler_h
#define FRCrashHandler_h

typedef void (*FRCrashLastChanceCallback)(int fd);

void FRCrashHandlerInstall(const char *reportPath, const char *header, FRCrashLastChanceCallback lastChance);
void FRCrashHandlerSetException(const char *text);

#endif
