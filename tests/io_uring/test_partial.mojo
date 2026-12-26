"""Refill, retry and drain a batch whose reads or submissions go wrong.

Each hook stands in for the system call that submits and waits. It edits the
queued entries or limits how many the kernel takes, so the completions are real.
"""

from std.os import remove, rmdir
from std.io.file import FileHandle
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_raises, assert_true
from std.time import perf_counter, sleep

from io_uring import Fd, FileRange, IoUring
from io_uring.positioned import _Address, _advance, _Batch, _enter
from io_uring.mojix.errno import Errno
from io_uring.mojix.io_uring import IoUringOp

comptime DEPTH = 8
comptime COUNT = 100
comptime LENGTH = 16
comptime UNREAD = UInt8(255)
comptime DELAY_NS = 100_000_000
comptime DELAY = Float64(DELAY_NS) / 1e9


def edit[slow: Int, bad: Int, short: Bool](ring: IoUring[], pending: UInt32):
    """Change queued entries, which are recognized by their file offset.

    Range `slow` becomes a timer that fails with ETIME after DELAY, range `bad`
    fails at once with EINVAL, and `short` cuts every read to 5 bytes.
    """
    for entry in range(pending):
        var index = (ring._sq.sqe_head + entry) & ring._sq.ring_mask
        ref sqe = ring._sq.sqes[unsafe_offset=index]
        var offset = Int(sqe.off_or_addr2_or_cmd_op)
        if offset == slow * LENGTH:
            # The destination holds the timer's duration. See read_all.
            sqe.opcode = IoUringOp.TIMEOUT
            sqe.off_or_addr2_or_cmd_op = 0
            sqe.len_or_poll_flags = 1
        elif offset == bad * LENGTH:
            sqe.opcode = IoUringOp(unsafe_id=255)
        elif short:
            sqe.len_or_poll_flags = min(sqe.len_or_poll_flags, 5)


def edited[
    slow: Int = -1, bad: Int = -1, short: Bool = False
](ring: IoUring[], pending: UInt32) -> Int64:
    edit[slow, bad, short](ring, pending)
    return _enter(ring, pending)


def trickle(ring: IoUring[], pending: UInt32) -> Int64:
    return _enter(ring, min(pending, 3))


def refuse[prefix: Int, rc: Int64](ring: IoUring[], pending: UInt32) -> Int64:
    """Take `prefix` entries over the ring's lifetime, then return rc."""
    var left = UInt32(prefix) - ring._sq.sqe_head
    if left:
        return _enter(ring, min(pending, left))
    return rc if pending else _enter(ring, 0)


def broken_wait(ring: IoUring[], pending: UInt32) -> Int64:
    edit[0, -1, False](ring, pending)
    return _enter(ring, pending) if pending else Int64(Errno.EBADF.id)


def byte(i: Int) -> UInt8:
    return UInt8(i * 7 % 251)


def read_all[
    enter: def(IoUring[], UInt32) thin -> Int64
](
    mut ring: IoUring[], file: FileHandle, mut dst: List[UInt8], slow: Int = -1
) raises:
    """Read COUNT ranges of LENGTH bytes. Every read must have retired."""
    for ref value in dst:
        value = UNREAD
    var base = dst.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    if slow >= 0:
        # A kernel timespec: seconds, then nanoseconds.
        var time = base.unsafe_offset(slow * LENGTH).unsafe_bitcast[Int64]()
        time.unsafe_write(0)
        time.unsafe_offset(1).unsafe_write(Int64(DELAY_NS))

    def packed(index: Int, before: Int) {imm base} -> _Address:
        return base.unsafe_offset(before)

    var requests = List[FileRange]()
    for i in range(COUNT):
        requests.append(FileRange(i * LENGTH, LENGTH))
    var batch = _Batch[DEPTH]()
    var fd = Fd.borrow(file)
    try:
        batch.read[enter](ring, fd, Span(requests), packed)
    finally:
        # A read still running would complete within this time.
        if slow >= 0:
            sleep(2 * DELAY)
        assert_equal(len(ring.sq()), DEPTH)
        assert_equal(len(ring.cq(wait_nr=0)), 0)


def check_range(dst: List[UInt8], i: Int) raises:
    for at in range(i * LENGTH, (i + 1) * LENGTH):
        assert_equal(dst[at], byte(at))


def check_unread(dst: List[UInt8], i: Int) raises:
    for at in range(i * LENGTH, (i + 1) * LENGTH):
        assert_equal(dst[at], UNREAD)


def failure(i: Int, error: Errno) -> String:
    return String(t"offset {i * LENGTH}, length {LENGTH}: errno {-error.id}")


def check_progress() raises:
    var request = FileRange(17, 7)
    var done = 0
    _advance(request, 2, done)
    _advance(request, Int(Errno.EINTR.id), done)
    _advance(request, 1, done)
    assert_equal(done, 3)
    with assert_raises(contains="unexpected EOF after 3 bytes"):
        _advance(request, 0, done)
    with assert_raises(contains=String(t"errno {-Errno.ECANCELED.id}")):
        _advance(request, Int(Errno.ECANCELED.id), done)
    with assert_raises(contains="completion exceeds remaining bytes"):
        _advance(request, 5, done)
    assert_equal(done, 3)
    _advance(request, 4, done)
    assert_equal(done, 7)


def check_refused[
    prefix: Int, rc: Int64, expected: Errno
](file: FileHandle, mut dst: List[UInt8]) raises:
    var ring = IoUring[](sq_entries=DEPTH)
    # With fewer than DEPTH entries taken, each refill waits behind the rest of
    # the first round, so the first refused entry is the earliest failure.
    with assert_raises(contains=failure(prefix, expected)):
        read_all[refuse[prefix, rc]](ring, file, dst)
    for i in range(prefix):
        check_range(dst, i)
    check_unread(dst, prefix)
    check_unread(dst, COUNT - 1)
    # The refused entries are gone, so the ring still works.
    read_all[_enter](ring, file, dst)
    for i in range(COUNT):
        check_range(dst, i)


def main() raises:
    check_progress()
    var directory = mkdtemp()
    var path = directory + "/partial"
    try:
        var data = List[UInt8](
            length=COUNT * LENGTH, fill_with=lambda i: byte(i)
        )
        var writer = open(path, "w")
        writer.write_bytes(data)
        writer^.close()
        var file = open(path, "r")
        var dst = List[UInt8](length=COUNT * LENGTH, fill=0)
        var ring = IoUring[](sq_entries=DEPTH)

        # The kernel takes part of the queue, or fills part of each read.
        read_all[trickle](ring, file, dst)
        assert_equal(dst, data)
        read_all[edited[short=True]](ring, file, dst)
        assert_equal(dst, data)

        # The kernel refuses the rest of the queue.
        comptime for prefix in [0, 1, 3, 7]:
            check_refused[prefix, 0, Errno.EIO](file, dst)
            check_refused[prefix, Int64(Errno.EACCES.id), Errno.EACCES](
                file, dst
            )

        # Later ranges are read while the first is still running, and the call
        # returns only after the first retires.
        var start = perf_counter()
        with assert_raises(contains=failure(0, Errno.ETIME)):
            read_all[edited[slow=0]](ring, file, dst, slow=0)
        assert_true(perf_counter() - start >= 3 * DELAY)
        for i in range(1, COUNT):
            check_range(dst, i)

        # A failure stops new pieces, but reads that are running still retire.
        with assert_raises(contains=failure(1, Errno.EINVAL)):
            read_all[edited[slow=4, bad=1]](ring, file, dst, slow=4)
        check_range(dst, 0)
        check_unread(dst, COUNT - 1)
        # The earliest failure in request order wins, even if it comes last.
        with assert_raises(contains=failure(1, Errno.ETIME)):
            read_all[edited[slow=1, bad=4]](ring, file, dst, slow=1)
        check_unread(dst, COUNT - 1)
        # Short reads before the failure go on to their end.
        with assert_raises(contains=failure(5, Errno.EINVAL)):
            read_all[edited[bad=5, short=True]](ring, file, dst)
        for i in range(5):
            check_range(dst, i)
        check_unread(dst, COUNT - 1)

        # A failed wait must not abandon the read it was waiting for.
        start = perf_counter()
        with assert_raises(contains=String(t"wait: errno {-Errno.EBADF.id}")):
            read_all[broken_wait](ring, file, dst, slow=0)
        assert_true(perf_counter() - start >= 3 * DELAY)

        read_all[_enter](ring, file, dst)
        assert_equal(dst, data)
    finally:
        remove(path)
        rmdir(directory)
