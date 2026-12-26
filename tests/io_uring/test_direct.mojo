"""Direct reads of any range, on the filesystem of the working directory.

Set IO_URING_TEST_DIR to test another one. Filesystems differ in what they
reject, so a hook also checks the alignment of every queued read.
"""

from std.os import getenv, remove, rmdir
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_raises, assert_true

from io_uring import (
    AlignedBuffer,
    DirectFile,
    Fd,
    FileRange,
    IoUring,
    PositionedReader,
)
from io_uring.direct import _BOUNCE
from io_uring.linux_raw.general import __NR_pread64
from io_uring.linux_raw.syscall import syscall
from io_uring.mojix.errno import Errno
from io_uring.positioned import (
    _Address,
    _Alignment,
    _Batch,
    _enter,
    _transfer_many,
)

comptime CHUNK = 1024 * 1024
comptime SIZE = 2 * CHUNK + 12345
comptime MARK = UInt8(29)
comptime DEPTH = 8
# The best size, or level with it, on each of the drives measured.
comptime LARGEST_READ = 512 * 1024


def byte(i: Int) -> UInt8:
    # Repeats at neither the block, the piece nor the queue length.
    return UInt8((i * 31 + (i >> 9) * 7 + (i >> 17)) & 255)


def check_bytes(dst: Span[UInt8, _], offset: Int) raises:
    for i in range(len(dst)):
        if dst[i] != byte(offset + i):
            raise Error(t"wrong byte {i} of the range at {offset}")


def check_combinations(mut reader: PositionedReader, file: DirectFile) raises:
    var unit = file.offset_alignment()
    var memory = file.memory_alignment()
    var buffer = AlignedBuffer(SIZE + 2 * unit, alignment=max(unit, 4096))
    var aligned = 0
    for offset in [0, unit, 1, unit - 1, unit + 1, CHUNK - 1, CHUNK]:
        for length in [
            1,
            unit - 1,
            unit,
            unit + 1,
            3 * unit,
            _BOUNCE - 1,
            _BOUNCE + unit,
            _BOUNCE + unit + 1,
            CHUNK + unit,
            CHUNK + 12344,
        ]:
            # The last two share or lack the offset's distance to a block.
            for shift in [0, memory, 1, offset % unit, offset % unit + 1]:
                var all = buffer.span()
                all.fill(MARK)
                var dst = all[shift : shift + length]
                var request = FileRange(offset, length)
                var fits = not (
                    offset % unit or length % unit or shift % memory
                )
                assert_equal(file.is_aligned(request, dst), fits)
                aligned += Int(fits)
                reader.read_into_at(file, offset, dst)
                check_bytes(dst, offset)
                for i in range(shift):
                    assert_equal(all[i], MARK)
                for i in range(shift + length, shift + length + unit):
                    assert_equal(all[i], MARK)
    assert_true(aligned > 0)


def check_end(mut reader: PositionedReader, file: DirectFile) raises:
    var unit = file.offset_alignment()
    var buffer = AlignedBuffer(SIZE + 4 * CHUNK, alignment=4096)
    # The whole file, whose size is not a multiple of the block.
    reader.read_into_at(file, 0, buffer.span()[:SIZE])
    check_bytes(buffer.span()[:SIZE], 0)
    reader.read_into_at(file, SIZE - 5, buffer.span()[:5])
    check_bytes(buffer.span()[:5], SIZE - 5)
    reader.read_into_at(file, SIZE + 5, buffer.span()[:0])

    var last = SIZE // unit * unit
    for offset in [0, 7, unit, last, last + 1, SIZE - 1]:
        for extra in [1, unit, CHUNK + 1, 3 * CHUNK]:
            var expected = String(
                t"offset {offset}, length {SIZE - offset + extra}: unexpected"
                t" EOF after {SIZE - offset} byte"
            )
            with assert_raises(contains=expected):
                reader.read_into_at(
                    file, offset, buffer.span()[: SIZE - offset + extra]
                )
    # Aligned and not, in the last block and beyond it.
    for offset in [SIZE, SIZE + 1, last + unit, last + unit + 1, SIZE + CHUNK]:
        for length in [1, unit, _BOUNCE + unit]:
            with assert_raises(contains="unexpected EOF after 0 bytes"):
                reader.read_into_at(file, offset, buffer.span()[:length])
    with assert_raises(contains="overflows"):
        reader.read_into_at(file, Int.max - 1, buffer.span()[:1])
    with assert_raises(contains="negative"):
        reader.read_into_at(file, -1, buffer.span()[:1])


def check_batches(mut reader: PositionedReader, file: DirectFile) raises:
    var ranges = List[FileRange]()
    for i in range(200):
        ranges.append(FileRange(i * 9973 % (SIZE - 5000), i * 37 % 5000))
    ranges.append(FileRange(3, CHUNK + 1))
    ranges.append(FileRange(0, 0))
    ranges.append(FileRange(8192, 4096))
    var total = FileRange.total_bytes(ranges)
    var data = List[UInt8](length=total + 2, fill=MARK)
    with assert_raises(contains="Destination length"):
        reader.read_many_into_at(file, Span(ranges), Span(data))
    reader.read_many_into_at(file, Span(ranges), Span(data)[1 : total + 1])
    var at = 1
    for request in ranges:
        check_bytes(Span(data)[at : at + request.length], request.offset)
        at += request.length
    assert_equal(data[0], MARK)
    assert_equal(data[total + 1], MARK)

    # The first failure in request order is raised, and the reader still works.
    ranges[5] = FileRange(SIZE - 1, 2)
    ranges[9] = FileRange(SIZE, 1)
    total = FileRange.total_bytes(ranges)
    data.resize(total, 0)
    with assert_raises(contains=String(t"offset {SIZE - 1}, length 2")):
        reader.read_many_into_at(file, Span(ranges), Span(data))
    reader.read_into_at(file, 1, Span(data)[:100])
    check_bytes(Span(data)[:100], 1)


def strict[
    offset: Int, memory: Int, limit: Int
](ring: IoUring[], pending: UInt32) -> Int64:
    """Refuse misaligned or oversized reads, and cut others to `limit` bytes."""
    for entry in range(pending):
        var index = (ring._sq.sqe_head + entry) & ring._sq.ring_mask
        ref sqe = ring._sq.sqes[unsafe_offset=index]
        # An entry that was cut already may be offered again.
        var length = Int(sqe.len_or_poll_flags)
        if (
            Int(sqe.off_or_addr2_or_cmd_op) % offset
            or (length % offset and length != limit)
            or length > LARGEST_READ
            or Int(sqe.addr_or_splice_off_in_or_msgring_cmd) % memory
        ):
            return Int64(Errno.EINVAL.id)
        sqe.len_or_poll_flags = min(sqe.len_or_poll_flags, UInt32(limit))
    return _enter(ring, pending)


def check_requests[offset: Int, memory: Int, limit: Int](path: String) raises:
    """Check each queued read, for alignments this filesystem may not have.

    The file is opened normally, so a read may stop in the middle of a block.
    """
    var file = open(path, "r")
    var fd = Fd.borrow(file)
    var ring = IoUring[](sq_entries=DEPTH)
    var batch = _Batch(DEPTH)
    var blocks = AlignedBuffer(DEPTH * _BOUNCE, alignment=offset)
    var buffer = AlignedBuffer(CHUNK + 4 * offset, alignment=offset)
    var alignment = _Alignment[True](
        offset,
        memory,
        blocks.span().unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin](),
    )
    for start in [0, 1, offset, offset - 1]:
        for length in [1, offset, 3 * offset + 1, CHUNK + 1]:
            for shift in [0, 1, memory, start % offset]:
                buffer.span().fill(MARK)
                var dst = buffer.span()[shift : shift + length]
                var base = dst.unsafe_ptr().unsafe_origin_cast[
                    MutUntrackedOrigin
                ]()

                def packed(index: Int, before: Int) {imm base} -> _Address:
                    return base.unsafe_offset(before)

                var ranges: Array[FileRange, 1] = [FileRange(start, length)]
                batch.run[strict[offset, memory, limit]](
                    ring, fd, Span(ranges), packed, alignment
                )
                check_bytes(dst, start)
                assert_equal(buffer.span()[shift + length], MARK)
    # Nothing may be in flight when these go away.
    _ = blocks^
    _ = buffer^


def check_kernel(file: DirectFile) raises:
    """Say whether this filesystem would notice a misaligned request."""
    var buffer = AlignedBuffer(8192, alignment=4096)
    var rc = syscall[__NR_pread64, Int](
        file._borrow().unsafe_fd(),
        buffer.span().unsafe_ptr(),
        4096,
        Int64(1),
    )
    print(
        t"alignment here: memory {file.memory_alignment()}, offset"
        t" {file.offset_alignment()}"
    )
    if rc != Int(Errno.EINVAL.id):
        assert_equal(rc, 4096)
        print(
            "SKIPPED rejection of misaligned reads: this filesystem accepts"
            " them"
        )


def check_buffer() raises:
    for alignment in [1, 512, 4096, 65536]:
        for length in [0, 1, 5000]:
            var buffer = AlignedBuffer(length, alignment=alignment)
            assert_equal(len(buffer), length)
            assert_equal(len(buffer.span()), length)
            assert_equal(Int(buffer.span().unsafe_ptr()) % alignment, 0)
            for value in buffer.span():
                assert_equal(value, 0)
            buffer.span().fill(7)
            var moved = buffer^
            assert_equal(Int(moved.span().unsafe_ptr()) % alignment, 0)
            for value in moved.span():
                assert_equal(value, 7)
    for alignment in [0, -4096, 3, 4095]:
        with assert_raises(contains="not a power of two"):
            _ = AlignedBuffer(1, alignment=alignment)
    with assert_raises(contains="negative length"):
        _ = AlignedBuffer(-1)


def main() raises:
    check_buffer()
    # procfs has no direct I/O.
    with assert_raises(contains="doesn't support O_DIRECT"):
        _ = DirectFile("/proc/version")

    var directory = mkdtemp(dir=getenv("IO_URING_TEST_DIR", "."))
    var path = directory + "/direct"
    try:
        with assert_raises(contains="errno 2"):
            _ = DirectFile(path)
        var writer = open(path, "w")
        writer.write_bytes(
            List[UInt8](length=SIZE, fill_with=lambda i: byte(i))
        )
        writer^.close()
        var file = DirectFile(path)
        check_kernel(file)
        var ring = PositionedReader()
        assert_equal(ring.method(), "uring")
        var sync = PositionedReader.synchronous()
        check_combinations(ring, file)
        check_combinations(sync, file)
        check_end(ring, file)
        check_end(sync, file)
        check_batches(ring, file)
        check_batches(sync, file)

        comptime whole = 1 << 30
        check_requests[4096, 4096, whole](path)
        check_requests[4096, 512, whole](path)
        check_requests[512, 4, whole](path)
        check_requests[65536, 65536, whole](path)
        # Short reads that end in the middle of a block.
        check_requests[4096, 4096, 5000](path)
        check_requests[512, 4, 700](path)
    finally:
        remove(path)
        rmdir(directory)
