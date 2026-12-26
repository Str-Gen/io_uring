// Report whether this host permits io_uring, without using the library: set up
// a ring, read the start of a file through it, and compare with pread.
#include <errno.h>
#include <fcntl.h>
#include <linux/io_uring.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

static int fail(const char *step, int error) {
    printf("io_uring: BLOCKED OR BROKEN at %s: %s (errno %d)\n", step,
           strerror(error), error);
    return 1;
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: %s FILE\n", argv[0]);
        return 2;
    }
    char expected[64], actual[64] = {0};
    int file = open(argv[1], O_RDONLY);
    if (file < 0 || pread(file, expected, sizeof expected, 0) != sizeof expected) {
        fprintf(stderr, "%s must be a readable file of at least 64 bytes\n", argv[1]);
        return 2;
    }

    struct io_uring_params p = {0};
    int ring = syscall(__NR_io_uring_setup, 4, &p);
    if (ring < 0)
        return fail("io_uring_setup", errno);
    printf("io_uring features: 0x%x\n", p.features);

    // Mapped separately, which works with and without FEAT_SINGLE_MMAP.
    char *sq = mmap(NULL, p.sq_off.array + p.sq_entries * sizeof(unsigned),
                    PROT_READ | PROT_WRITE, MAP_SHARED, ring, IORING_OFF_SQ_RING);
    char *cq = mmap(NULL, p.cq_off.cqes + p.cq_entries * sizeof(struct io_uring_cqe),
                    PROT_READ | PROT_WRITE, MAP_SHARED, ring, IORING_OFF_CQ_RING);
    struct io_uring_sqe *sqe =
        mmap(NULL, p.sq_entries * sizeof *sqe, PROT_READ | PROT_WRITE,
             MAP_SHARED, ring, IORING_OFF_SQES);
    if (sq == MAP_FAILED || cq == MAP_FAILED || sqe == MAP_FAILED)
        return fail("mmap", errno);

    memset(sqe, 0, sizeof *sqe);
    sqe->opcode = IORING_OP_READ;
    sqe->fd = file;
    sqe->addr = (unsigned long)actual;
    sqe->len = sizeof actual;
    sqe->user_data = 42;
    ((unsigned *)(sq + p.sq_off.array))[0] = 0;
    __atomic_store_n((unsigned *)(sq + p.sq_off.tail), 1, __ATOMIC_RELEASE);

    if (syscall(__NR_io_uring_enter, ring, 1, 1, IORING_ENTER_GETEVENTS, NULL, 0) != 1)
        return fail("io_uring_enter", errno);
    if (__atomic_load_n((unsigned *)(cq + p.cq_off.tail), __ATOMIC_ACQUIRE) != 1)
        return fail("completion", EIO);
    struct io_uring_cqe *cqe = (struct io_uring_cqe *)(cq + p.cq_off.cqes);
    if (cqe->res < 0)
        return fail("read", -cqe->res);
    if (cqe->user_data != 42 || cqe->res != sizeof actual ||
        memcmp(expected, actual, sizeof actual))
        return fail("read contents", EIO);
    printf("io_uring: WORKS (setup and one %d-byte read)\n", cqe->res);
    return 0;
}
