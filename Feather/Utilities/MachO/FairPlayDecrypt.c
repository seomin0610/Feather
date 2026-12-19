//
//  FairPlayDecrypt.c
//  Feather
//

#include "FairPlayDecrypt.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <mach/mach.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <libkern/OSByteOrder.h>

#ifndef SYS_mremap_encrypted
#define SYS_mremap_encrypted 489
#endif

#pragma mark - mremap_encrypted

typedef int (*_mremap_fn)(void *, size_t, uint32_t, uint32_t, uint32_t);

static int _raw_mremap_encrypted(void *addr, size_t len, uint32_t cryptid,
                                 uint32_t cputype, uint32_t cpusubtype) {
#if defined(__arm64__)
    register uint64_t x0 __asm__("x0") = (uint64_t)addr;
    register uint64_t x1 __asm__("x1") = (uint64_t)len;
    register uint64_t x2 __asm__("x2") = (uint64_t)cryptid;
    register uint64_t x3 __asm__("x3") = (uint64_t)cputype;
    register uint64_t x4 __asm__("x4") = (uint64_t)cpusubtype;
    register uint64_t x16 __asm__("x16") = SYS_mremap_encrypted;
    uint64_t carry;
    __asm__ volatile("svc #0x80\n\tcset %[c], cs"
                     : "+r"(x0), "+r"(x1), [c] "=r"(carry)
                     : "r"(x2), "r"(x3), "r"(x4), "r"(x16)
                     : "memory", "cc");
    if (carry) {
        errno = (int)x0;
        return -1;
    }
    return (int)x0;
#else
    (void)addr; (void)len; (void)cryptid; (void)cputype; (void)cpusubtype;
    errno = ENOTSUP;
    return -1;
#endif
}

static _mremap_fn _mremap_ptr = NULL;
static pthread_once_t _mremap_once = PTHREAD_ONCE_INIT;

static void _resolve_mremap_once(void) {
    _mremap_ptr = (_mremap_fn)dlsym(RTLD_DEFAULT, "mremap_encrypted");
}

static int _mremap_encrypted(void *addr, size_t len, uint32_t cryptid,
                             uint32_t cputype, uint32_t cpusubtype) {
    pthread_once(&_mremap_once, _resolve_mremap_once);
    if (_mremap_ptr) return _mremap_ptr(addr, len, cryptid, cputype, cpusubtype);
    return _raw_mremap_encrypted(addr, len, cryptid, cputype, cpusubtype);
}

#pragma mark - helpers

static double _entropy(const uint64_t histogram[256], uint64_t n) {
    if (!n) return 0;
    double e = 0;
    for (int i = 0; i < 256; i++) {
        if (!histogram[i]) continue;
        double q = (double)histogram[i] / (double)n;
        e -= q * log2(q);
    }
    return e;
}

static uint32_t _code_words(const uint8_t *p, size_t n) {
    uint32_t count = 0;
    for (size_t i = 0; i + 4 <= n; i += 4) {
        uint32_t w;
        memcpy(&w, p + i, 4);
        if (w == 0xd65f03c0 || w == 0xd503237f ||
            w == 0xd65f0fff) {
            count++;
        }
    }
    return count;
}

static bool _pread_full(int fd, void *buf, size_t n, off_t off) {
    uint8_t *p = buf;
    while (n) {
        ssize_t r = pread(fd, p, n, off);
        if (r <= 0) {
            if (r < 0 && errno == EINTR) continue;
            return false;
        }
        p += r; n -= (size_t)r; off += r;
    }
    return true;
}

static bool _pwrite_full(int fd, const void *buf, size_t n, off_t off) {
    const uint8_t *p = buf;
    while (n) {
        ssize_t r = pwrite(fd, p, n, off);
        if (r <= 0) {
            if (r < 0 && errno == EINTR) continue;
            return false;
        }
        p += r; n -= (size_t)r; off += r;
    }
    return true;
}

#pragma mark - slice parsing

#define _MAX_SLICES 8

typedef struct {
    uint64_t slice_off;
    uint64_t slice_size;
    uint32_t cputype;
    uint32_t cpusubtype;
    uint64_t enc_lc_off;
    uint32_t cryptoff;
    uint32_t cryptsize;
    uint32_t cryptid;
    uint32_t cs_off;
    uint32_t cs_size;
    bool has_enc;
} _slice_t;

static int _parse_thin(int fd, uint64_t off, uint64_t size, _slice_t *s) {
    if (size < sizeof(struct mach_header_64)) return -1;
    struct mach_header_64 mh;
    if (!_pread_full(fd, &mh, sizeof mh, (off_t)off)) return -1;
    if (mh.magic != MH_MAGIC_64) return -1;

    memset(s, 0, sizeof *s);
    s->slice_off = off;
    s->slice_size = size;
    s->cputype = mh.cputype;
    s->cpusubtype = mh.cpusubtype;

    if (mh.sizeofcmds > 16u * 1024u * 1024u ||
        (uint64_t)mh.sizeofcmds > size - sizeof(struct mach_header_64)) {
        return -1;
    }
    uint8_t *cmds = malloc(mh.sizeofcmds ? mh.sizeofcmds : 1);
    if (!cmds || !_pread_full(fd, cmds, mh.sizeofcmds, (off_t)(off + sizeof mh))) {
        free(cmds);
        return -1;
    }
    uint64_t pos = 0;
    uint64_t limit = mh.sizeofcmds;
    for (uint32_t i = 0; i < mh.ncmds && pos + sizeof(struct load_command) <= limit; i++) {
        struct load_command lc;
        memcpy(&lc, cmds + pos, sizeof lc);
        if (lc.cmdsize < sizeof(struct load_command) ||
            (lc.cmdsize & 3u) != 0 ||
            (uint64_t)lc.cmdsize > limit - pos) break;

        if (lc.cmd == LC_ENCRYPTION_INFO_64 || lc.cmd == LC_ENCRYPTION_INFO) {
            size_t min_size = (lc.cmd == LC_ENCRYPTION_INFO_64)
                ? sizeof(struct encryption_info_command_64)
                : sizeof(struct encryption_info_command);
            if (lc.cmdsize < min_size) break;
            struct encryption_info_command e;
            memcpy(&e, cmds + pos, sizeof e);
            if (!s->has_enc || s->cryptid == 0 || e.cryptid != 0) {
                s->has_enc = true;
                s->enc_lc_off = off + sizeof mh + pos;
                s->cryptoff = e.cryptoff;
                s->cryptsize = e.cryptsize;
                s->cryptid = e.cryptid;
            }
        } else if (lc.cmd == LC_CODE_SIGNATURE) {
            if (lc.cmdsize < sizeof(struct linkedit_data_command)) break;
            struct linkedit_data_command l;
            memcpy(&l, cmds + pos, sizeof l);
            s->cs_off = l.dataoff;
            s->cs_size = l.datasize;
        }
        pos += lc.cmdsize;
    }
    free(cmds);
    return 0;
}

static int _parse_file(const char *path, _slice_t *slices, int max, int *count) {
    *count = 0;
    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0) {
        close(fd);
        return -1;
    }
    uint32_t magic = 0;
    if (!_pread_full(fd, &magic, 4, 0)) { close(fd); return -1; }

    int rc = 0;
    if (magic == FAT_CIGAM || magic == FAT_CIGAM_64) {
        bool is64 = (magic == FAT_CIGAM_64);
        struct fat_header fh;
        if (!_pread_full(fd, &fh, sizeof fh, 0)) { close(fd); return -1; }
        uint32_t n = OSSwapBigToHostInt32(fh.nfat_arch);
        if (n > 64) n = 64;
        uint64_t p = sizeof fh;
        for (uint32_t i = 0; i < n && *count < max; i++) {
            uint64_t o = 0, sz = 0;
            uint32_t ct = 0;
            if (is64) {
                struct fat_arch_64 fa;
                if (!_pread_full(fd, &fa, sizeof fa, (off_t)p)) break;
                p += sizeof fa;
                o = OSSwapBigToHostInt64(fa.offset);
                sz = OSSwapBigToHostInt64(fa.size);
                ct = OSSwapBigToHostInt32(fa.cputype);
            } else {
                struct fat_arch fa;
                if (!_pread_full(fd, &fa, sizeof fa, (off_t)p)) break;
                p += sizeof fa;
                o = OSSwapBigToHostInt32(fa.offset);
                sz = OSSwapBigToHostInt32(fa.size);
                ct = OSSwapBigToHostInt32(fa.cputype);
            }
            if (!(ct & CPU_ARCH_ABI64)) continue;
            if (o > (uint64_t)st.st_size || sz > (uint64_t)st.st_size - o) continue;
            if (_parse_thin(fd, o, sz, &slices[*count]) == 0) (*count)++;
        }
    } else if (magic == MH_MAGIC_64) {
        rc = _parse_thin(fd, 0, (uint64_t)st.st_size, &slices[0]);
        if (rc == 0) *count = 1;
    } else {
        rc = -1;
    }
    close(fd);
    return rc;
}

#pragma mark - attempt

enum {
    _MODE_R_CID2  = 1,
    _MODE_RX_CID1 = 2,
};

typedef struct {
    int mode;
    bool addsigs;
    int sig_errno;
    int mmap_errno;
    int mremap_ret;
    int mremap_errno;
    uint64_t pages_total;
    uint64_t pages_ok;
    bool changed;
    uint32_t ret_before;
    uint32_t ret_after;
    double ent_before;
    double ent_after;
} _attempt_t;

static bool _attempt_hard_ok(const _attempt_t *a) {
    return a->mremap_ret == 0 && a->pages_ok == a->pages_total && a->changed;
}

static bool _attempt_looks_decrypted(const _attempt_t *a) {
    if (!_attempt_hard_ok(a) || !(a->ent_before > 7.9)) return false;
    double drop = a->ent_before - a->ent_after;
    if (a->ent_after < 7.5 && drop >= 0.5) return true;
    return a->ent_after < 7.8 && drop >= 0.2 && a->ret_after >= a->ret_before + 8;
}

static int _attempt(const char *path, const _slice_t *s, int mode, bool addsigs,
                    int out_fd, _attempt_t *res) {
    memset(res, 0, sizeof *res);
    res->mode = mode;
    res->addsigs = addsigs;
    res->mremap_ret = -1;

    int pg = getpagesize();
    if (pg <= 0) return -1;
    const uint64_t page = (uint64_t)pg;
    if (!s->has_enc || s->cryptsize == 0) return -1;
    if (s->slice_off % page) return -1;
    if (s->cryptoff % 4096) return -1;

    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) { res->mmap_errno = errno; return -1; }

    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0) {
        res->mmap_errno = errno ? errno : EINVAL;
        close(fd);
        return -1;
    }
    uint64_t fsz = (uint64_t)st.st_size;
    if (s->slice_off > fsz || s->slice_size > fsz - s->slice_off ||
        (uint64_t)s->cryptoff > s->slice_size ||
        (uint64_t)s->cryptsize > s->slice_size - (uint64_t)s->cryptoff) {
        res->mmap_errno = EINVAL;
        close(fd);
        return -1;
    }

    if (addsigs && s->cs_size &&
        (uint64_t)s->cs_off <= s->slice_size &&
        (uint64_t)s->cs_size <= s->slice_size - (uint64_t)s->cs_off) {
        fsignatures_t fs = {
            .fs_file_start = (off_t)s->slice_off,
            .fs_blob_start = (void *)(uintptr_t)s->cs_off,
            .fs_blob_size = s->cs_size,
        };
        if (fcntl(fd, F_ADDFILESIGS_RETURN, &fs) == -1) res->sig_errno = errno;
    }

    uint64_t crypt_end = (uint64_t)s->cryptoff + (uint64_t)s->cryptsize;
    uint64_t map_len = (crypt_end + page - 1) & ~(page - 1);
    if (map_len == 0 || map_len > SIZE_MAX) {
        res->mmap_errno = EOVERFLOW;
        close(fd);
        return -1;
    }
    int prot = PROT_READ | (mode == _MODE_RX_CID1 ? PROT_EXEC : 0);
    uint8_t *base = mmap(NULL, (size_t)map_len, prot, MAP_PRIVATE, fd, (off_t)s->slice_off);
    if (base == MAP_FAILED) {
        res->mmap_errno = errno;
        close(fd);
        return -1;
    }

    // 4 MB windows cap peak memory so huge game binaries never trigger Jetsam.
    uint64_t window = 4u * 1024u * 1024u;
    window = (window / page) * page;
    size_t buf_cap = (size_t)((uint64_t)s->cryptsize < window ? (uint64_t)s->cryptsize : window);
    uint8_t *orig_chunk = malloc(buf_cap);
    uint8_t *plain_chunk = malloc(buf_cap);
    if (!orig_chunk || !plain_chunk) {
        free(orig_chunk); free(plain_chunk);
        munmap(base, (size_t)map_len);
        close(fd);
        res->mmap_errno = ENOMEM;
        return -1;
    }

    uint64_t hist_before[256] = {0};
    uint64_t hist_after[256] = {0};

    for (uint64_t off = 0; off < (uint64_t)s->cryptsize; off += window) {
        size_t chunk_len = (size_t)(((uint64_t)s->cryptsize - off < window)
                                    ? ((uint64_t)s->cryptsize - off) : window);
        if (!_pread_full(fd, orig_chunk, chunk_len, (off_t)(s->slice_off + s->cryptoff + off))) {
            free(orig_chunk); free(plain_chunk);
            munmap(base, (size_t)map_len);
            close(fd);
            res->mmap_errno = EIO;
            return -1;
        }
        for (size_t i = 0; i < chunk_len; i++) hist_before[orig_chunk[i]]++;
        res->ret_before += _code_words(orig_chunk, chunk_len);
    }
    res->ent_before = _entropy(hist_before, s->cryptsize);

    uint32_t cryptid = (mode == _MODE_R_CID2) ? 2 : 1;
    errno = 0;
    res->mremap_ret = _mremap_encrypted(base + s->cryptoff, s->cryptsize, cryptid,
                                        s->cputype, s->cpusubtype);
    res->mremap_errno = res->mremap_ret == 0 ? 0 : errno;

    bool write_ok = true;
    if (res->mremap_ret == 0) {
        uint64_t total = ((uint64_t)s->cryptsize + page - 1) / page;
        res->pages_total = total;
        for (uint64_t off = 0; off < (uint64_t)s->cryptsize; off += window) {
            size_t chunk_len = (size_t)(((uint64_t)s->cryptsize - off < window)
                                        ? ((uint64_t)s->cryptsize - off) : window);
            if (!_pread_full(fd, orig_chunk, chunk_len, (off_t)(s->slice_off + s->cryptoff + off))) {
                write_ok = false;
                break;
            }
            // vm_read_overwrite turns a FairPlay refusal into an error instead of SIGBUS
            for (size_t p_off = 0; p_off < chunk_len; p_off += (size_t)page) {
                size_t n = (p_off + (size_t)page <= chunk_len) ? (size_t)page : (chunk_len - p_off);
                vm_size_t got = 0;
                kern_return_t kr = vm_read_overwrite(
                    mach_task_self(),
                    (vm_address_t)(base + s->cryptoff + off + p_off),
                    (vm_size_t)n,
                    (vm_address_t)(plain_chunk + p_off),
                    &got);
                if (kr == KERN_SUCCESS && got == n) {
                    res->pages_ok++;
                } else {
                    memset(plain_chunk + p_off, 0, n);
                }
            }
            if (!res->changed && memcmp(orig_chunk, plain_chunk, chunk_len) != 0) {
                res->changed = true;
            }
            res->ret_after += _code_words(plain_chunk, chunk_len);
            for (size_t i = 0; i < chunk_len; i++) hist_after[plain_chunk[i]]++;

            if (out_fd >= 0 &&
                !_pwrite_full(out_fd, plain_chunk, chunk_len,
                              (off_t)(s->slice_off + s->cryptoff + off))) {
                write_ok = false;
                break;
            }
        }
        res->ent_after = _entropy(hist_after, s->cryptsize);
    }

    free(orig_chunk);
    free(plain_chunk);
    munmap(base, (size_t)map_len);
    close(fd);
    return (write_ok && res->mremap_ret == 0 && res->pages_ok == res->pages_total && res->changed) ? 0 : -1;
}

#pragma mark - file copy

static int _copy_file(const char *src, const char *dst) {
    int in = open(src, O_RDONLY | O_NOFOLLOW);
    if (in < 0) return -1;
    struct stat st;
    if (fstat(in, &st) != 0 || !S_ISREG(st.st_mode)) { close(in); return -1; }
    int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, (st.st_mode & 0777) | 0600);
    if (out < 0) { close(in); return -1; }
    uint8_t *buf = malloc(1 << 20);
    if (!buf) { close(in); close(out); unlink(dst); return -1; }
    off_t written = 0;
    int rc = 0;
    for (;;) {
        ssize_t r = read(in, buf, 1 << 20);
        if (r == 0) break;
        if (r < 0) {
            if (errno == EINTR) continue;
            rc = -1;
            break;
        }
        if (!_pwrite_full(out, buf, (size_t)r, written)) { rc = -1; break; }
        written += r;
    }
    free(buf);
    close(in); close(out);
    if (rc != 0) unlink(dst);
    return rc;
}

#pragma mark - public entrypoint

static const char *_mode_name(int mode) {
    switch (mode) {
        case _MODE_R_CID2:  return "R/cid2";
        case _MODE_RX_CID1: return "RX/cid1";
    }
    return "?";
}

int fp_decrypt_run(const char *binary_path,
                   const char *output_path,
                   char *error_out,
                   size_t error_out_size,
                   uint32_t *slices_out) {
    if (error_out && error_out_size > 0) error_out[0] = '\0';
    if (slices_out) *slices_out = 0;
    if (!binary_path || !output_path) {
        if (error_out) strlcpy(error_out, "invalid arguments", error_out_size);
        return 1;
    }

    _slice_t slices[_MAX_SLICES];
    int count = 0;
    if (_parse_file(binary_path, slices, _MAX_SLICES, &count) != 0 || count == 0) {
        if (error_out) strlcpy(error_out, "failed to parse Mach-O", error_out_size);
        return 2;
    }

    bool encrypted = false;
    for (int i = 0; i < count; i++) {
        if (slices[i].has_enc && slices[i].cryptid != 0) { encrypted = true; break; }
    }
    if (!encrypted) {
        if (error_out) strlcpy(error_out, "no encrypted slices found", error_out_size);
        return 6;
    }

    if (_copy_file(binary_path, output_path) != 0) {
        if (error_out) strlcpy(error_out, "failed to create output file", error_out_size);
        return 7;
    }

    int out_fd = open(output_path, O_RDWR | O_NOFOLLOW);
    if (out_fd < 0) {
        if (error_out) strlcpy(error_out, "failed to open output file", error_out_size);
        return 7;
    }

    // cryptid=2 needs only PROT_READ and skips AMFI, cryptid=1 is the dyld-style fallback
    const struct { int mode; bool addsigs; } order[] = {
        {_MODE_R_CID2,  false},
        {_MODE_R_CID2,  true },
        {_MODE_RX_CID1, false},
        {_MODE_RX_CID1, true },
    };

    uint32_t slices_decrypted = 0;
    _attempt_t shown = {0};
    bool rejected = false;
    int rc = 0;

    for (int i = 0; i < count; i++) {
        const _slice_t *s = &slices[i];
        if (!s->has_enc || s->cryptid == 0) continue;
        off_t cryptid_off = (off_t)(s->enc_lc_off + offsetof(struct encryption_info_command, cryptid));

        if (s->cryptsize == 0) {
            uint32_t zero = 0;
            if (!_pwrite_full(out_fd, &zero, 4, cryptid_off)) { rc = -1; break; }
            continue;
        }

        bool done = false;
        for (size_t k = 0; k < sizeof order / sizeof order[0] && !done; k++) {
            _attempt_t a;
            int ar = _attempt(binary_path, s, order[k].mode, order[k].addsigs, out_fd, &a);
            if (k == 0) shown = a;
            done = ar == 0 && _attempt_looks_decrypted(&a);
            if (!done && _attempt_hard_ok(&a)) {
                shown = a;
                rejected = true;
                break;
            }
        }

        if (!done) { rc = -1; break; }

        uint32_t zero = 0;
        if (!_pwrite_full(out_fd, &zero, 4, cryptid_off)) { rc = -1; break; }
        slices_decrypted++;
    }

    close(out_fd);

    if (rc != 0) {
        unlink(output_path);
        if (error_out) {
            snprintf(error_out, error_out_size,
                     "%s %s%s (mremap=%d errno=%d %s "
                     "pages=%llu/%llu changed=%d entropy %.2f->%.2f code %u->%u)",
                     rejected ? "decrypted bytes failed the plausibility check at" : "decryption failed at",
                     _mode_name(shown.mode), shown.addsigs ? "+sigs" : "",
                     shown.mremap_ret, shown.mremap_errno,
                     shown.mremap_errno ? strerror(shown.mremap_errno) : "ok",
                     (unsigned long long)shown.pages_ok,
                     (unsigned long long)shown.pages_total,
                     shown.changed ? 1 : 0,
                     shown.ent_before, shown.ent_after,
                     shown.ret_before, shown.ret_after);
        }
        return 5;
    }

    if (slices_out) *slices_out = slices_decrypted;
    return 0;
}
