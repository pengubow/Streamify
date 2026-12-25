#include <sys/syscall.h>
#include <unistd.h>
#include <zlib.h>

// FALLOC_FL_KEEP_SIZE | FALLOC_FL_PUNCH_HOLE
static inline long punch_hole(int file, long long offset, long long length) {
    return syscall(SYS_fallocate, file, 0x01 | 0x02, offset, length);
}
