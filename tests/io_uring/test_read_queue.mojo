"""Run reads in the background, including slow, short, failed and refused ones.

Each hook stands in for the system call that submits and waits. It edits the
queued entries or limits how many the kernel takes, so the completions are real.
"""

from std.ffi import external_call
from std.os import remove, rmdir
from std.tempfile import mkdtemp
from std.testing import (
    assert_equal,
    assert_false,
    assert_not_equal,
    assert_raises,
    assert_true,
)
from std.time import perf_counter, sleep

from io_uring import (
    AlignedBuffer,
    DirectFile,
    FileRange,
    Finished,
    IoBuffer,
    IoUring,
    ReadQueue,
    RequestId,
    SharedFile,
)
from io_uring.mojix.errno import Errno
from io_uring.mojix.io_uring import IoUringOp
from io_uring.read_queue import _enter_queue

comptime LENGTH = 16
comptime COUNT = 100
comptime SIZE = 3 * 1024 * 1024 + 12345
comptime UNREAD = UInt8(255)
comptime DELAY_NS = 100_000_000
comptime DELAY = Float64(DELAY_NS) / 1e9


def byte(i: Int) -> UInt8:
    return UInt8((i * 7 + (i >> 11)) % 251)


def edited[
    slow: Int = -1, bad: Int = -1, short: Bool = False
](ring: IoUring[], pending: UInt32, min_complete: UInt32) -> Int64:
    """Change queued entries, which are recognized by their file offset.

    Range `slow` becomes a timer that fails with ETIME after DELAY, range `bad`
    fails at once with EINVAL, and `short` cuts every read to 5 bytes.
    """
    for entry in range(pending):
        var index = (ring._sq.sqe_head + entry) & ring._sq.ring_mask
        ref sqe = ring._sq.sqes[unsafe_offset=index]
        var offset = Int(sqe.off_or_addr2_or_cmd_op)
        if offset == slow * LENGTH:
            # The buffer holds the timer's duration. See timer.
            sqe.opcode = IoUringOp.TIMEOUT
            sqe.off_or_addr2_or_cmd_op = 0
            sqe.len_or_poll_flags = 1
        elif offset == bad * LENGTH:
            sqe.opcode = IoUringOp(unsafe_id=255)
        elif short:
            sqe.len_or_poll_flags = min(sqe.len_or_poll_flags, 5)
    return _enter_queue(ring, pending, min_complete)


def trickle(ring: IoUring[], pending: UInt32, min_complete: UInt32) -> Int64:
    return _enter_queue(ring, min(pending, 3), min_complete)


def refuse[
    prefix: Int, rc: Int64
](ring: IoUring[], pending: UInt32, min_complete: UInt32) -> Int64:
    """Take `prefix` entries over the ring's lifetime, then return rc."""
    var left = UInt32(prefix) - min(UInt32(prefix), ring._sq.sqe_head)
    if left:
        return _enter_queue(ring, min(pending, left), min_complete)
    return rc if pending else _enter_queue(ring, 0, min_complete)


def broken_wait(
    ring: IoUring[], pending: UInt32, min_complete: UInt32
) -> Int64:
    if pending:
        return edited[slow=0](ring, pending, 0)
    return Int64(Errno.EBADF.id)


def blank() raises -> AlignedBuffer:
    var buffer = AlignedBuffer(LENGTH)
    buffer.span().fill(UNREAD)
    return buffer^


def timer() raises -> AlignedBuffer:
    """Return a kernel timespec: seconds, then nanoseconds."""
    var buffer = AlignedBuffer(LENGTH)
    var time = buffer.span().unsafe_ptr().unsafe_bitcast[Int64]()
    time.unsafe_offset(1).unsafe_write(Int64(DELAY_NS))
    return buffer^


def small(i: Int) -> FileRange:
    return FileRange(i * LENGTH, LENGTH)


def next(mut queue: ReadQueue) raises -> Finished[queue.Buffer]:
    guard case .some(var done) = queue.wait() else:
        raise Error("no request is pending")
    return done^


def check_bytes(data: Span[UInt8, _], offset: Int) raises:
    for i in range(len(data)):
        if data[i] != byte(offset + i):
            raise Error(t"wrong byte at {offset + i}")


def check_error(var done: Finished, expected: String) raises:
    with assert_raises(contains=expected):
        _ = done^.take()


def failure(i: Int, error: Errno) -> String:
    return String(t"offset {i * LENGTH}, length {LENGTH}: errno {-error.id}")


def check_all(mut queue: ReadQueue[AlignedBuffer], file: SharedFile) raises:
    """Read COUNT small ranges and check that each comes back once."""
    var offsets = Dict[RequestId, Int]()
    for i in range(COUNT):
        offsets[queue.read(file, small(i), blank())] = i * LENGTH
    assert_equal(len(offsets), COUNT)
    assert_equal(queue.pending(), COUNT)
    queue.submit()
    while queue.pending():
        var done = next(queue)
        assert_equal(offsets.pop(done.id), done.range.offset)
        var offset = done.range.offset
        var buffer = done^.take()
        check_bytes(buffer.span(), offset)
    assert_equal(len(offsets), 0)
    assert_false(queue.wait())


def check_ranges(mut queue: ReadQueue[AlignedBuffer], file: SharedFile) raises:
    """Read ranges of many pieces, at and past the end, and empty ones."""
    comptime MIB = 1024 * 1024
    var ranges: List[FileRange] = [
        FileRange(0, SIZE),
        FileRange(1, 2 * MIB + 1),
        FileRange(MIB, MIB),
        FileRange(SIZE - 5, 5),
        FileRange(4096, 8192),
        FileRange(4097, 70000),
        FileRange(Int.max, 0),
    ]
    for request in ranges:
        # Longer than the range, so that writing past it would show.
        var buffer = AlignedBuffer(min(request.length, SIZE) + 3)
        buffer.span().fill(UNREAD)
        _ = queue.read(file, request, buffer^)
    var past = queue.read(
        file, FileRange(7, SIZE + MIB), AlignedBuffer(SIZE + MIB)
    )
    var beyond = queue.read(file, FileRange(SIZE, 1), AlignedBuffer(1))
    queue.submit()
    for _ in range(len(ranges) + 2):
        var done = next(queue)
        if done.id == past:
            check_error(done^, String(t"unexpected EOF after {SIZE - 7} bytes"))
        elif done.id == beyond:
            check_error(done^, "unexpected EOF after 0 bytes")
        else:
            var request = done.range
            var buffer = done^.take()
            check_bytes(buffer.span()[: request.length], request.offset)
            for value in buffer.span()[request.length :]:
                assert_equal(value, UNREAD)

    with assert_raises(contains="buffer is too small"):
        _ = queue.read(file, FileRange(0, 17), blank())
    with assert_raises(contains="negative"):
        _ = queue.read(file, FileRange(-1, 1), blank())
    with assert_raises(contains="overflows"):
        _ = queue.read(file, FileRange(Int.max, 1), blank())
    assert_equal(queue.pending(), 0)


def check_order(file: SharedFile) raises:
    """Later requests overtake a slow one, and only wait blocks."""
    var queue = ReadQueue[_enter=edited[slow=0]](depth=8)
    var slow = queue.read(file, small(0), timer())
    var fast = queue.read(file, small(1), blank())
    var start = perf_counter()
    queue.submit()
    var done = next(queue)
    assert_equal(done.id, fast)
    assert_false(done.error)
    assert_false(queue.poll())
    assert_equal(queue.pending(), 1)
    assert_true(perf_counter() - start < DELAY)

    # An event loop sees the slow one arrive on the descriptor.
    guard case .some(var fd) = queue.poll_fd() else:
        raise Error("no descriptor")
    var request: Array[Int32, 2] = [fd, 1]
    assert_equal(
        external_call["poll", Int32](Pointer(to=request), UInt64(1), Int32(0)),
        0,
    )
    assert_equal(
        external_call["poll", Int32](
            Pointer(to=request), UInt64(1), Int32(5000)
        ),
        1,
    )
    assert_true(perf_counter() - start >= 0.9 * DELAY)
    guard case .some(var last) = queue.poll() else:
        raise Error("the descriptor was readable without progress")
    assert_equal(last.id, slow)
    check_error(last^, failure(0, Errno.ETIME))
    assert_false(queue.poll())


def check_failures(file: SharedFile) raises:
    """A failed request leaves the others alone, and its buffer is reusable."""
    var queue = ReadQueue[_enter=edited[bad=5, short=True]](depth=8)
    for i in range(COUNT):
        _ = queue.read(file, small(i), blank())
    var failed = 0
    while queue.pending():
        var done = next(queue)
        var offset = done.range.offset
        if offset == 5 * LENGTH:
            failed += 1
            var id = done.id
            guard case .some(ref error) = done.error else:
                raise Error("range 5 did not fail")
            assert_true(failure(5, Errno.EINVAL) in String(error))
            var again = queue.read(file, small(6), done^.into_buffer())
            assert_not_equal(again, id)
        else:
            var buffer = done^.take()
            check_bytes(buffer.span(), offset)
    assert_equal(failed, 1)


def check_refused[
    prefix: Int, rc: Int64, expected: Errno
](file: SharedFile) raises:
    var queue = ReadQueue[_enter=refuse[prefix, rc]](depth=8)
    for i in range(8):
        _ = queue.read(file, small(i), blank())
    queue.submit()
    var failed = 0
    while queue.pending():
        var done = next(queue)
        var i = done.range.offset // LENGTH
        if i < prefix:
            var buffer = done^.take()
            check_bytes(buffer.span(), i * LENGTH)
        else:
            failed += 1
            check_error(done^, failure(i, expected))
    assert_equal(failed, 8 - prefix)


def start_and_drop(file: SharedFile) raises:
    var queue = ReadQueue[_enter=edited[slow=0]](depth=2)
    _ = queue.read(file, small(0), timer())
    for i in range(1, COUNT):
        _ = queue.read(file, small(i), blank())
    # A long request that has started only some of its pieces.
    _ = queue.read(file, FileRange(LENGTH, SIZE // 2), AlignedBuffer(SIZE // 2))
    queue.submit()


def check_drop(file: SharedFile) raises:
    var start = perf_counter()
    start_and_drop(file)
    assert_true(perf_counter() - start >= DELAY)

    # When waiting fails, the queue must not hang or free the memory.
    start = perf_counter()
    var queue = ReadQueue[_enter=broken_wait](depth=2)
    _ = queue.read(file, small(0), timer())
    with assert_raises(contains=String(t"wait: errno {-Errno.EBADF.id}")):
        _ = queue.wait()
    assert_equal(queue.pending(), 1)
    _ = queue^
    assert_true(perf_counter() - start < DELAY)
    sleep(2 * DELAY)


struct ListBuffer(IoBuffer):
    """Memory of a type that the library doesn't know."""

    var data: List[UInt8]

    def __init__(out self, length: Int):
        self.data = List[UInt8](length=length, fill=UNREAD)

    def span[o: Origin, //](ref[o] self) -> Span[UInt8, o]:
        # SAFETY: the list never reallocates here, and self owns it.
        return Span(
            unsafe_ptr=self.data.unsafe_ptr()
            .unsafe_mut_cast[o.mut]()
            .unsafe_origin_cast[o](),
            length=len(self.data),
        )


def check_other_buffer(file: SharedFile) raises:
    var queue = ReadQueue[ListBuffer]()
    _ = queue.read(file, FileRange(3, 1000), ListBuffer(1000))
    var buffer = next(queue).take()
    check_bytes(buffer.span(), 3)


def check_fallback(file: SharedFile) raises:
    # With no descriptors to spare, the kernel really refuses a new ring.
    comptime RLIMIT_NOFILE = Int32(7)
    var limit = Array[UInt64, 2](fill=0)
    if external_call["getrlimit", Int32](RLIMIT_NOFILE, Pointer(to=limit)):
        raise Error("getrlimit failed")
    var saved = limit[0]
    limit[0] = 0
    if external_call["setrlimit", Int32](RLIMIT_NOFILE, Pointer(to=limit)):
        raise Error("setrlimit failed")
    var refused = False
    try:
        _ = ReadQueue()
    except:
        refused = True
    var queue: ReadQueue[AlignedBuffer]
    try:
        queue = ReadQueue(allow_fallback=True)
    finally:
        limit[0] = saved
        _ = external_call["setrlimit", Int32](RLIMIT_NOFILE, Pointer(to=limit))
    assert_true(refused)
    assert_equal(queue.method(), "pread")
    assert_true(queue.fallback_reason())
    assert_false(queue.poll_fd())
    _ = queue.read(file, small(0), blank())
    queue.submit()
    assert_false(queue.poll())
    _ = next(queue)
    check_all(queue, file)
    check_ranges(queue, file)


def main() raises:
    var directory = mkdtemp()
    var path = directory + "/queue"
    try:
        var data = List[UInt8](length=SIZE, fill_with=lambda i: byte(i))
        var writer = open(path, "w")
        writer.write_bytes(data)
        writer^.close()
        var file = SharedFile(open(path, "r"))

        with assert_raises(contains="depth 0"):
            _ = ReadQueue(depth=0)
        for depth in [1, 2, 7, 32, 256]:
            var queue = ReadQueue(depth=depth)
            assert_equal(queue.method(), "uring")
            assert_false(queue.wait())
            for _ in range(2):
                check_all(queue, file)
                check_ranges(queue, file)
        try:
            var direct = SharedFile(DirectFile(path))
            for depth in [1, 32]:
                var queue = ReadQueue(depth=depth)
                check_all(queue, direct)
                check_ranges(queue, direct)
                check_all(queue, file)
        except err:
            guard "support O_DIRECT" in String(err) else:
                raise err^
            print("SKIPPED direct reads:", err)

        var slow_kernel = ReadQueue[_enter=trickle](depth=8)
        for i in range(COUNT):
            _ = slow_kernel.read(file, small(i), blank())
        while slow_kernel.pending():
            var done = next(slow_kernel)
            var offset = done.range.offset
            var buffer = done^.take()
            check_bytes(buffer.span(), offset)

        check_order(file)
        check_failures(file)
        comptime for prefix in [0, 1, 3, 7]:
            check_refused[prefix, 0, Errno.EIO](file)
            check_refused[prefix, Int64(Errno.EACCES.id), Errno.EACCES](file)
        check_drop(file)
        check_other_buffer(file)
        check_fallback(file)
    finally:
        remove(path)
        rmdir(directory)
