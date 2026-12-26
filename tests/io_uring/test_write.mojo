"""Write with PositionedWriter and WriteQueue, and read everything back.

Each hook stands in for the system call that submits and waits. It edits the
queued entries or limits how many the kernel takes, so the completions are real.
"""

from std.io.file import FileHandle
from std.os import getenv, remove, rmdir
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_raises, assert_true

from io_uring import (
    AlignedBuffer,
    DirectFile,
    Fd,
    FileRange,
    Finished,
    Fsync,
    IoUring,
    PositionedReader,
    PositionedWriter,
    SharedFile,
    WriteQueue,
)
from io_uring.mojix.errno import Errno
from io_uring.mojix.io_uring import IoUringFsyncFlags, IoUringOp
from io_uring.positioned import _Address, _Batch, _enter
from io_uring.queue import _enter_queue

comptime LENGTH = 16
comptime COUNT = 100
comptime MIB = 1024 * 1024


def byte(i: Int) -> UInt8:
    return UInt8((i * 7 + (i >> 11)) % 251)


def pattern(length: Int, start: Int = 0) -> List[UInt8]:
    var data = List[UInt8](length=length, fill=0)
    for i in range(length):
        data[i] = byte(start + i)
    return data^


def buffer(length: Int, start: Int) raises -> AlignedBuffer:
    var result = AlignedBuffer(length)
    for i in range(length):
        result.span()[i] = byte(start + i)
    return result^


def contents(path: String) raises -> List[UInt8]:
    return open(path, "r").read_bytes()


def check_bytes(data: Span[UInt8, _], offset: Int) raises:
    for i in range(len(data)):
        if data[i] != byte(offset + i):
            raise Error(t"wrong byte at {offset + i}")


def empty(path: String) raises:
    open(path, "w").close()


def small(i: Int) -> FileRange:
    return FileRange(i * LENGTH, LENGTH)


def failure(i: Int, error: Errno) -> String:
    return String(
        t"write at offset {i * LENGTH}, length {LENGTH}: errno {-error.id}"
    )


def edit[bad: Int, short: Bool](ring: IoUring[], pending: UInt32):
    """Make range `bad` fail with EINVAL, and cut every write to 5 bytes."""
    for entry in range(pending):
        var index = (ring._sq.sqe_head + entry) & ring._sq.ring_mask
        ref sqe = ring._sq.sqes[unsafe_offset=index]
        if Int(sqe.off_or_addr2_or_cmd_op) == bad * LENGTH:
            sqe.opcode = IoUringOp(unsafe_id=255)
        elif short:
            sqe.len_or_poll_flags = min(sqe.len_or_poll_flags, 5)


def edited[
    bad: Int = -1, short: Bool = False
](ring: IoUring[], pending: UInt32) -> Int64:
    edit[bad, short](ring, pending)
    return _enter(ring, pending)


def trickle(ring: IoUring[], pending: UInt32) -> Int64:
    return _enter(ring, min(pending, 3))


def refuse(ring: IoUring[], pending: UInt32) -> Int64:
    """Take 3 entries over the ring's lifetime."""
    var left = UInt32(3) - min(UInt32(3), ring._sq.sqe_head)
    if left:
        return _enter(ring, min(pending, left))
    return Int64(Errno.EACCES.id) if pending else _enter(ring, 0)


def edited_queue(
    ring: IoUring[], pending: UInt32, min_complete: UInt32
) -> Int64:
    edit[5, True](ring, pending)
    return _enter_queue(ring, pending, min_complete)


def write_all[
    enter: def(IoUring[], UInt32) thin -> Int64
](mut ring: IoUring[], file: FileHandle, src: List[UInt8]) raises:
    var base = (
        src.unsafe_ptr()
        .unsafe_mut_cast[True]()
        .unsafe_origin_cast[MutUntrackedOrigin]()
    )

    def packed(index: Int, before: Int) {imm base} -> _Address:
        return base.unsafe_offset(before)

    var requests = List[FileRange]()
    for i in range(COUNT):
        requests.append(small(i))
    var batch = _Batch[writes=True](8)
    try:
        batch.run[enter](ring, Fd.borrow(file), Span(requests), packed)
    finally:
        assert_equal(len(ring.sq()), 8)
        assert_equal(len(ring.cq(wait_nr=0)), 0)


def check_faults(path: String) raises:
    empty(path)
    var file = open(path, "rw")
    var src = pattern(COUNT * LENGTH)
    var ring = IoUring[](sq_entries=8)
    write_all[trickle](ring, file, src)
    assert_equal(contents(path), src)
    empty(path)
    write_all[edited[short=True]](ring, file, src)
    assert_equal(contents(path), src)

    # Ranges before the failed one are complete. Nothing is said of the others.
    empty(path)
    with assert_raises(contains=failure(5, Errno.EINVAL)):
        write_all[edited[bad=5, short=True]](ring, file, src)
    check_bytes(contents(path)[: 5 * LENGTH], 0)
    write_all[_enter](ring, file, src)
    assert_equal(contents(path), src)

    var refused = IoUring[](sq_entries=8)
    with assert_raises(contains=failure(3, Errno.EACCES)):
        write_all[refuse](refused, file, src)
    write_all[_enter](refused, file, src)


def check_writer(mut writer: PositionedWriter, path: String) raises:
    empty(path)
    var file = open(path, "rw")
    _ = file.seek(3)
    # Out of order, past the end of the file, empty, and longer than a piece.
    var ranges: List[FileRange] = [
        FileRange(5 * MIB, 7),
        FileRange(1, 2 * MIB + 5),
        FileRange(Int.max, 0),
        FileRange(0, 1),
    ]
    var src = List[UInt8]()
    for request in ranges:
        src.extend(pattern(request.length, request.offset))
    writer.write_many_from_at(file, ranges, src)
    writer.write_from_at(file, 3 * MIB, pattern(10, 3 * MIB))
    writer.write_from_at(file, 0, Span(src)[:0])
    writer.sync(file)
    writer.sync(file, data_only=True)
    assert_equal(file.seek(0, 1), 3)
    var data = contents(path)
    assert_equal(len(data), 5 * MIB + 7)
    check_bytes(Span(data)[: 2 * MIB + 6], 0)
    check_bytes(Span(data)[3 * MIB : 3 * MIB + 10], 3 * MIB)
    check_bytes(Span(data)[5 * MIB :], 5 * MIB)
    # The gaps are holes.
    assert_equal(data[2 * MIB + 6], 0)
    assert_equal(data[5 * MIB - 1], 0)

    var two = pattern(2)
    with assert_raises(contains="Source length"):
        writer.write_many_from_at(file, ranges, two)
    with assert_raises(contains="write at offset -1, length 2: negative"):
        writer.write_from_at(file, -1, two)
    with assert_raises(contains="overflows"):
        writer.write_from_at(file, Int.max, two)
    with assert_raises(contains="offset 0, length 2: errno 9"):
        writer.write_from_at(open(path, "r"), 0, two)
    with assert_raises(contains="append mode"):
        writer.write_from_at(open(path, "a"), 0, two)
    assert_equal(len(contents(path)), 5 * MIB + 7)
    # This device answers every write as a full disk does.
    with assert_raises(contains=String(t"errno {-Errno.ENOSPC.id}")):
        writer.write_from_at(open("/dev/full", "rw"), 0, two)
    writer.write_from_at(file, 0, two)


def next(mut queue: WriteQueue) raises -> Finished[queue.Buffer]:
    guard case .some(var done) = queue.wait() else:
        raise Error("no request is pending")
    return done^


def check_queue(path: String, depth: Int) raises:
    empty(path)
    var file = SharedFile(open(path, "rw"))
    var queue = WriteQueue(depth=depth)
    comptime SIZE = 3 * MIB
    var start = COUNT * LENGTH
    _ = queue.write(file, FileRange(start, SIZE), buffer(SIZE, start))
    for i in range(COUNT):
        # Longer than the range. The rest must not be written.
        var data = buffer(LENGTH + 4, i * LENGTH)
        data.span()[LENGTH:].fill(255)
        _ = queue.write(
            file, small(COUNT - 1 - i), buffer(LENGTH, (COUNT - 1 - i) * LENGTH)
        )
        _ = queue.write(file, small(i), data^)
    queue.submit()
    queue.sync(file)
    assert_equal(queue.pending(), 2 * COUNT + 1)
    # sync ran every request, so all of it is there before the first wait.
    var data = contents(path)
    assert_equal(len(data), start + SIZE)
    check_bytes(data, 0)
    while queue.pending():
        _ = next(queue).take()
    queue.sync(file, data_only=True)
    assert_false(queue.wait())

    with assert_raises(contains="append mode"):
        _ = queue.write(
            SharedFile(open(path, "a")), FileRange(0, 1), AlignedBuffer(1)
        )
    with assert_raises(contains="write at offset 0, length 2: buffer is too"):
        _ = queue.write(file, FileRange(0, 2), AlignedBuffer(1))
    # sync leaves reporting a failed write to wait.
    var full = SharedFile(open("/dev/full", "rw"))
    var bad = queue.write(full, FileRange(0, 1), AlignedBuffer(1))
    var good = queue.write(file, FileRange(0, 1), buffer(1, 0))
    queue.sync(file)
    for _ in range(2):
        var done = next(queue)
        if done.id == bad:
            with assert_raises(contains=String(t"errno {-Errno.ENOSPC.id}")):
                _ = done^.take()
        else:
            assert_equal(done.id, good)
            _ = done^.take()


def check_queue_faults(path: String) raises:
    empty(path)
    var file = SharedFile(open(path, "rw"))
    var queue = WriteQueue[_enter=edited_queue](depth=8)
    for i in range(COUNT):
        _ = queue.write(file, small(i), buffer(LENGTH, i * LENGTH))
    var failed = 0
    while queue.pending():
        var done = next(queue)
        if done.range.offset == 5 * LENGTH:
            failed += 1
            with assert_raises(contains=failure(5, Errno.EINVAL)):
                _ = done^.take()
        else:
            _ = done^.take()
    assert_equal(failed, 1)
    var data = contents(path)
    for i in range(COUNT):
        if i != 5:
            check_bytes(data[i * LENGTH : (i + 1) * LENGTH], i * LENGTH)


def check_direct(path: String) raises:
    empty(path)
    var file: DirectFile
    try:
        file = DirectFile(path, writable=True)
    except err:
        guard "support O_DIRECT" in String(err) else:
            raise err^
        print("SKIPPED direct writes:", err)
        return
    var block = file.offset_alignment()
    var size = 2 * MIB + block
    var src = buffer(size + block, 0)
    for depth in [1, 32]:
        var writer = PositionedWriter(depth=depth)
        writer.write_from_at(file, 0, src.span()[:size])
        writer.sync(file)
        check_bytes(contents(path), 0)
        for shift in [(1, 0, 0), (0, 1, 0), (0, 0, 1)]:
            var from_ = shift[2]
            with assert_raises(contains="not aligned for direct I/O"):
                writer.write_from_at(
                    file,
                    shift[0],
                    src.span()[from_ : from_ + block - shift[1]],
                )
        assert_equal(len(contents(path)), size)
    var shared = SharedFile(file^)
    var queue = WriteQueue()
    with assert_raises(contains="not aligned for direct I/O"):
        _ = queue.write(shared, FileRange(1, block), AlignedBuffer(block))
    _ = queue.write(shared, FileRange(size, block), buffer(block, size))
    queue.sync(shared)
    _ = next(queue).take()
    var data = contents(path)
    assert_equal(len(data), size + block)
    check_bytes(data, 0)


def check_fsync(path: String) raises:
    var file = open(path, "rw")
    var ring = IoUring(sq_entries=2)
    var sq = ring.sq()
    _ = Fsync(sq.__next__(), Fd.borrow(file)).user_data(1)
    _ = (
        Fsync(sq.__next__(), Fd.borrow(file))
        .fsync_flags(IoUringFsyncFlags.DATASYNC)
        .user_data(2)
    )
    _ = ring.submit_and_wait(wait_nr=2)
    var seen = 0
    for cqe in ring.cq(wait_nr=0):
        assert_equal(cqe.res, 0)
        seen += Int(cqe.user_data)
    assert_equal(seen, 3)
    file^.close()
    # A device that can't be flushed says so.
    with assert_raises(contains="sync failed: errno 22"):
        PositionedWriter.synchronous().sync(open("/dev/full", "rw"))


def check_reader_depth(path: String) raises:
    var file = open(path, "w")
    file.write_bytes(pattern(MIB))
    file^.close()
    with assert_raises(contains="depth 0"):
        _ = PositionedReader(depth=0)
    var ranges = List[FileRange]()
    for i in range(1000):
        ranges.append(FileRange(i * 1000, 1000))
    for depth in [1, 3, 256]:
        var reader = PositionedReader(depth=depth)
        var dst = List[UInt8](length=1000_000, fill=0)
        reader.read_many_into_at(open(path, "r"), ranges, dst)
        check_bytes(dst, 0)
        try:
            var direct = DirectFile(path)
            Span(dst).fill(0)
            reader.read_many_into_at(direct, ranges, dst)
            check_bytes(dst, 0)
        except err:
            guard "support O_DIRECT" in String(err) else:
                raise err^


def main() raises:
    var directory = mkdtemp(dir=getenv("IO_URING_TEST_DIR", "."))
    var path = directory + "/written"
    try:
        for depth in [1, 2, 32, 256]:
            var writer = PositionedWriter(depth=depth)
            assert_equal(writer.method(), "uring")
            check_writer(writer, path)
            check_queue(path, depth)
        var plain = PositionedWriter.synchronous()
        assert_equal(plain.method(), "pwrite")
        check_writer(plain, path)
        check_faults(path)
        check_queue_faults(path)
        check_direct(path)
        check_fsync(path)
        check_reader_depth(path)
    finally:
        remove(path)
        rmdir(directory)
