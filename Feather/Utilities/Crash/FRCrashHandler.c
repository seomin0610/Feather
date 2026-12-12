//
//  FRCrashHandler.c
//  Feather
//

#include "FRCrashHandler.h"

#include <execinfo.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static const int kSignals[] = { SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGSEGV, SIGSYS, SIGTRAP };
enum { kSignalCount = sizeof(kSignals) / sizeof(kSignals[0]) };

static struct sigaction s_previous[kSignalCount];
static char *s_reportPath;
static char *s_header;
static FRCrashLastChanceCallback s_lastChance;
static char s_exception[32768];
static volatile sig_atomic_t s_hasException;
static int s_installed;

static void _writeText(int fd, const char *text) {
	if (text) {
		write(fd, text, strlen(text));
	}
}

static void _writeNumber(int fd, uint64_t value, unsigned base) {
	char buffer[32];
	int index = sizeof(buffer);
	do {
		buffer[--index] = "0123456789abcdef"[value % base];
		value /= base;
	} while (value && index > 0);
	write(fd, buffer + index, sizeof(buffer) - index);
}

static const char *_signalName(int sig) {
	switch (sig) {
	case SIGABRT: return "SIGABRT";
	case SIGBUS: return "SIGBUS";
	case SIGFPE: return "SIGFPE";
	case SIGILL: return "SIGILL";
	case SIGSEGV: return "SIGSEGV";
	case SIGSYS: return "SIGSYS";
	case SIGTRAP: return "SIGTRAP";
	default: return "UNKNOWN";
	}
}

static void _restore(void) {
	for (int i = 0; i < kSignalCount; i++) {
		sigaction(kSignals[i], &s_previous[i], NULL);
	}
}

static void _handle(int sig, siginfo_t *info, void *context) {
	_restore();

	int fd = open(s_reportPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd >= 0) {
		_writeText(fd, s_header);
		_writeText(fd, "Time: ");
		_writeNumber(fd, (uint64_t)time(NULL), 10);
		_writeText(fd, "\nSignal: ");
		_writeText(fd, _signalName(sig));
		_writeText(fd, " (");
		_writeNumber(fd, (uint64_t)sig, 10);
		_writeText(fd, ")\n");
		if ((sig == SIGSEGV || sig == SIGBUS) && info) {
			_writeText(fd, "Fault Address: 0x");
			_writeNumber(fd, (uint64_t)(uintptr_t)info->si_addr, 16);
			_writeText(fd, "\n");
		}
		_writeText(fd, "\n");

		if (s_hasException) {
			_writeText(fd, s_exception);
		} else {
			void *frames[128];
			int count = backtrace(frames, 128);
			_writeText(fd, "Backtrace:\n");
			backtrace_symbols_fd(frames, count, fd);
		}
		_writeText(fd, "\n");
		fsync(fd);

		if (s_lastChance) {
			alarm(5);
			s_lastChance(fd);
			alarm(0);
		}
		close(fd);
	}

	raise(sig);
}

void FRCrashHandlerInstall(const char *reportPath, const char *header, FRCrashLastChanceCallback lastChance) {
	if (s_installed) {
		return;
	}
	s_installed = 1;

	s_reportPath = strdup(reportPath);
	s_header = strdup(header);
	s_lastChance = lastChance;

	stack_t stack = {0};
	stack.ss_size = 512 * 1024;
	stack.ss_sp = malloc(stack.ss_size);
	if (stack.ss_sp) {
		sigaltstack(&stack, NULL);
	}

	struct sigaction action = {0};
	action.sa_sigaction = _handle;
	action.sa_flags = SA_SIGINFO | SA_ONSTACK;
	sigemptyset(&action.sa_mask);

	for (int i = 0; i < kSignalCount; i++) {
		sigaction(kSignals[i], &action, &s_previous[i]);
	}
}

void FRCrashHandlerSetException(const char *text) {
	if (!text) {
		return;
	}
	strlcpy(s_exception, text, sizeof(s_exception));
	s_hasException = 1;
}
