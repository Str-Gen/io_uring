"""Reads that run while the caller computes."""

from std.collections import Deque
from std.io.file import FileHandle
from std.memory import ArcPointer, Layout, alloc
from std.os import abort

from .cq import CqPtr
from .direct import _BOUNCE, AlignedBuffer, DirectFile, IoBuffer
from .file_range import FileRange
from .mojix.errno import Errno
from .mojix.fd import Fd
from .mojix.io_uring import (
    NO_ENTER_ARG,
    IoUringEnterFlags,
    IoUringSqeFlags,
    _io_uring_enter_result,
)
from .op import Read
from .params import SQ_ENTRIES_MAX
from .positioned import (
    _CHUNK,
    _DIRECT_CHUNK,
    _Address,
    _advance,
    _Alignment,
    _pread,
    _Slot,
    _unsubmit,
)
from .qp import IoUring

# The kernel copies cached data, and prepares uncached reads, inside the call
# that submits them. From this size on, a kernel worker does it instead, so that
# submitting returns sooner. With 32 reads of 16 KiB in flight on btrfs that was
# also faster overall. For smaller ones, waking the worker costs too much.
comptime _WORKER_BYTES = 16 * 1024


struct _OpenFile(Movable):
    var plain: Optional[FileHandle]
    var direct: Optional[DirectFile]

    def __init__(out self, var file: FileHandle):
        self.plain = file^
        self.direct = None

    def __init__(out self, var file: DirectFile):
        self.plain = None
        self.direct = file^


struct SharedFile(ImplicitlyCopyable):
    """An open file that requests keep open until they finish.

    Copies refer to the same open file, which closes with the last of them.
    """

    var _file: ArcPointer[_OpenFile]
    var _fd: Int32
    var _offset: Int
    var _memory: Int

    def __init__(out self, var file: FileHandle):
        """Take ownership of an ordinary file."""
        self._fd = Fd.borrow(file).unsafe_fd()
        self._offset = 1
        self._memory = 1
        self._file = ArcPointer(_OpenFile(file^))

    def __init__(out self, var file: DirectFile):
        """Take ownership of a file opened with O_DIRECT."""
        self._fd = file._borrow().unsafe_fd()
        self._offset = file.offset_alignment()
        self._memory = file.memory_alignment()
        self._file = ArcPointer(_OpenFile(file^))

    def _is_direct(self) -> Bool:
        return self._offset > 1

    def fd(self) -> Fd[origin_of(self)]:
        """Borrow the descriptor."""
        # SAFETY: self keeps the file open.
        return Fd[origin_of(self)](unsafe_fd=self._fd)

    def _alignment(self, bounce: _Address) -> _Alignment[True]:
        return _Alignment[True](
            self._offset,
            self._memory,
            bounce,
            _DIRECT_CHUNK if self._is_direct() else _CHUNK,
        )


struct RequestId(Equatable, Hashable, TrivialRegisterPassable, Writable):
    """Identifies one request of a queue. A queue never reuses an ID."""

    var _value: UInt64

    def __init__(out self, *, _value: UInt64):
        self._value = _value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._value)


struct Finished[Buffer: IoBuffer](Movable):
    """A request that finished or failed, with the buffer it used."""

    var id: RequestId
    """The ID that read returned."""
    var range: FileRange
    """The requested range."""
    var error: Optional[Error]
    """Why the request failed. The buffer may then be partly filled."""
    var _buffer: Self.Buffer

    def __init__(
        out self,
        id: RequestId,
        range: FileRange,
        var error: Optional[Error],
        var buffer: Self.Buffer,
    ):
        self.id = id
        self.range = range
        self.error = error^
        self._buffer = buffer^

    def take(deinit self) raises -> Self.Buffer:
        """Return the buffer, or raise if the request failed."""
        if case .some(ref error) = self.error:
            raise error.copy()
        return self._buffer^

    def into_buffer(deinit self) -> Self.Buffer:
        """Return the buffer even if the request failed."""
        return self._buffer^


struct _Job[Buffer: IoBuffer](Movable):
    """A request whose pieces are not all done."""

    var id: RequestId
    var file: SharedFile
    var range: FileRange
    var buffer: Self.Buffer
    var next: Int
    """Position within the range where the next piece starts."""
    var running: Int
    """Number of slots that hold one of its pieces."""
    var failed: Optional[_Slot]
    """The failure nearest the start of the range."""

    def __init__(
        out self,
        id: RequestId,
        file: SharedFile,
        range: FileRange,
        var buffer: Self.Buffer,
    ):
        self.id = id
        self.file = file
        self.range = range
        self.buffer = buffer^
        self.next = 0
        self.running = 0
        self.failed = None

    def dest(self) -> _Address:
        # SAFETY: the job owns the buffer until no slot refers to it.
        return (
            self.buffer.span()
            .unsafe_ptr()
            .unsafe_mut_cast[True]()
            .unsafe_origin_cast[MutUntrackedOrigin]()
        )

    def finish(deinit self) -> Finished[Self.Buffer]:
        """Hand over the buffer, with the error that failed describes."""
        var error: Optional[Error] = None
        if case .some(ref slot) = self.failed:
            var done = slot.done
            try:
                _advance(self.range, slot.result, done)
            except err:
                error = err^
        return Finished(self.id, self.range, error^, self.buffer^)


def _enter_queue(
    ring: IoUring[], pending: UInt32, min_complete: UInt32
) -> Int64:
    """Submit pending entries, then wait for min_complete completions."""
    var flags = IoUringEnterFlags()
    if min_complete:
        flags |= IoUringEnterFlags.GETEVENTS
    return _io_uring_enter_result(
        ring.fd, pending, min_complete, flags, NO_ENTER_ARG
    )


struct ReadQueue[
    Buffer: IoBuffer = AlignedBuffer,
    *,
    _enter: def(IoUring[], UInt32, UInt32) thin -> Int64 = _enter_queue,
](Movable):
    """Runs reads in the background and hands each back when it finishes.

    read adds a request, submit starts what fits, and poll or wait returns
    finished requests in any order. Only wait blocks. Requests are split into
    pieces, of which at most `depth` run at once. The rest start when you call
    submit, poll or wait. Nothing starts between calls.

    The queue owns each buffer from read until it returns the request. Dropping
    the queue discards what hasn't started and waits for what has. Mojo drops
    it after its last use, so keep it while you want its reads to run.

    Use a queue from one thread at a time.

    Parameters:
        Buffer: The type of memory that requests use.
        _enter: Stands in for the system call in tests.
    """

    var _ring: Optional[IoUring[]]
    var _fallback_reason: Optional[String]
    var _jobs: List[Optional[_Job[Self.Buffer]]]
    var _free_jobs: List[Int]
    var _waiting: Deque[Int]
    """Jobs with pieces left to start. Only the first can have started some."""
    var _finished: Deque[Int]
    """Jobs to hand back."""
    var _slots: List[_Slot]
    var _free_slots: List[Int]
    var _bounce: Optional[AlignedBuffer]
    """Blocks for misaligned direct reads, allocated when first needed."""
    var _next_id: UInt64

    def __init__(
        out self, *, depth: Int = 32, allow_fallback: Bool = False
    ) raises:
        """Set up a ring.

        Args:
            depth: The most pieces to run at once. Fast drives need more than
                32 to reach their peak with small reads.
            allow_fallback: Use pread if ring setup fails. Reads then run only
                inside wait, so they can't overlap with computation.
        """
        if depth < 1 or depth > SQ_ENTRIES_MAX:
            raise Error(t"depth {depth} is not from 1 through {SQ_ENTRIES_MAX}")
        self._fallback_reason = None
        try:
            self._ring = IoUring[](sq_entries=UInt32(depth))
        except err:
            guard allow_fallback else:
                raise Error(
                    t"io_uring setup failed: {err}. Pass allow_fallback=True to"
                    t" use pread instead"
                )
            self._ring = None
            self._fallback_reason = String(err)
        var slots = depth if self._ring else 1
        self._jobs = []
        self._free_jobs = []
        self._waiting = Deque[Int]()
        self._finished = Deque[Int]()
        self._slots = List[_Slot](length=slots, fill=_Slot())
        self._free_slots = List[Int](capacity=slots)
        for i in range(slots):
            self._free_slots.append(i)
        self._bounce = None
        self._next_id = 0

    def __deinit__(deinit self):
        """Wait for running reads and discard the other requests."""
        if len(self._waiting):
            ref first = self._job(self._waiting[0])
            first.next = first.range.length
            self._waiting.clear()
        while self._running():
            # A finished job would keep _pump from waiting.
            self._finished.clear()
            if self._pump(wait=True) and self._running():
                # The kernel may still write to this memory, so never free it.
                _leak(self._jobs^)
                _leak(self._bounce^)
                return

    def fallback_reason(self) -> Optional[String]:
        """Return the setup error if this queue fell back to pread."""
        return self._fallback_reason.copy()

    def method(self) -> StaticString:
        """Return "uring" or "pread"."""
        return "uring" if self._ring else "pread"

    def pending(self) -> Int:
        """Return how many requests have not been handed back."""
        return len(self._jobs) - len(self._free_jobs)

    def poll_fd(self) -> Optional[Int32]:
        """Return a descriptor for an event loop, or None with pread.

        If poll returned None and requests are pending, the descriptor becomes
        readable once there is progress. Then call poll until it returns None.
        The queue owns the descriptor.
        """
        if case .some(ref ring) = self._ring:
            return ring.fd.unsafe_fd()
        return None

    def read(
        mut self, file: SharedFile, range: FileRange, var buffer: Self.Buffer
    ) raises -> RequestId:
        """Add a request that fills the start of buffer with the whole range.

        This doesn't start it. Call submit once after adding a group.

        Raises:
            If the range is invalid or longer than the buffer, which is dropped.
        """
        var requests: Array[FileRange, 1] = [range]
        _ = FileRange.total_bytes(requests)
        if range.length > len(buffer.span()):
            raise range._error("buffer is too small")
        if range.offset + range.length > Int.max - _BOUNCE and range.length:
            raise range._error("end offset overflows Int")
        var id = RequestId(_value=self._next_id)
        var job = _Job(id, file, range, buffer^)
        var misaligned = (range.offset | range.length) & (
            file._offset - 1
        ) or Int(job.dest()) & (file._memory - 1)
        if misaligned and not self._bounce:
            self._allocate_bounce()
        self._next_id += 1
        var index: Int
        if len(self._free_jobs):
            index = self._free_jobs.pop()
            self._jobs[index] = job^
        else:
            index = len(self._jobs)
            self._jobs.append(job^)
        if range.length:
            self._waiting.append(index)
        else:
            self._finished.append(index)
        return id

    def submit(mut self):
        """Start as many added pieces as fit, without waiting.

        A read that the kernel refuses is returned as a failed request.
        """
        if self._ring:
            _ = self._pump(wait=False)

    def poll(mut self) -> Optional[Finished[Self.Buffer]]:
        """Return a finished request, or None if there is none yet.

        This also submits. With pread it never reads, so call wait instead.
        """
        if not len(self._finished):
            self.submit()
        return self._pop()

    def wait(mut self) raises -> Optional[Finished[Self.Buffer]]:
        """Return a finished request, waiting for one if necessary.

        This also submits. None means that no request is pending.

        Raises:
            If waiting itself fails. The requests then stay pending. A failed
            read doesn't raise here but is returned with its error.
        """
        while not len(self._finished) and self.pending():
            if not self._ring:
                self._read_next()
                break
            var rc = self._pump(wait=True)
            if rc and not len(self._finished):
                raise Error(t"io_uring completion wait: errno {-rc}")
        return self._pop()

    def _job(
        ref self, index: Int
    ) -> ref[self._jobs[index].value()] _Job[Self.Buffer]:
        return self._jobs[index].value()

    def _running(self) -> Int:
        return len(self._slots) - len(self._free_slots)

    def _allocate_bounce(mut self) raises:
        # Every supported alignment divides _BOUNCE, so one allocation serves
        # all files. It can't be replaced while reads are running.
        self._bounce = AlignedBuffer(
            _BOUNCE * len(self._slots), alignment=_BOUNCE
        )

    def _alignment(self, file: SharedFile) -> _Alignment[True]:
        var bounce = _Address.unsafe_dangling()
        if case .some(ref blocks) = self._bounce:
            # SAFETY: the queue keeps the blocks until no read is running.
            bounce = (
                blocks.span()
                .unsafe_ptr()
                .unsafe_mut_cast[True]()
                .unsafe_origin_cast[MutUntrackedOrigin]()
            )
        return file._alignment(bounce)

    def _pop(mut self) -> Optional[Finished[Self.Buffer]]:
        guard len(self._finished) else:
            return None
        var index = _pop_first(self._finished)
        var job = self._jobs[index].take()
        self._free_jobs.append(index)
        return job^.finish()

    def _pump(mut self, *, wait: Bool) -> Int64:
        """Collect completions, start pieces, and submit them.

        With wait, block unless something has completed. Return the negated
        errno of a failed wait, or zero.
        """
        self._ring.value()._cq.sync_tail()
        while True:
            guard case .some((var i, var result)) = self._next_result() else:
                break
            self._slots[i].result = result
            self._settle(i)
        while len(self._free_slots) and len(self._waiting):
            self._start(self._waiting[0])

        while True:
            ref ring = self._ring.value()
            var pending = ring._sq.flush()
            var block = False
            if wait and not len(self._finished):
                ring._cq.sync_tail()
                block = not ring._cq
            guard pending or block else:
                return 0
            var rc = Self._enter(ring, pending, UInt32(block))
            var left = ring._sq.flush()
            if rc == 0 and pending and left == pending:
                # Nothing else can consume these entries. Don't retry forever.
                rc = Int64(Errno.EIO.id)
            if rc < 0 and rc != Int64(Errno.EINTR.id):
                guard left else:
                    return rc
                self._refuse(Int(rc))
                return 0
            guard left else:
                return 0

    def _next_result(mut self) -> Optional[Tuple[Int, Int]]:
        """Take one completion: its slot, and a byte count or negated errno."""
        for cqe in CqPtr(self._ring.value()._cq):
            return (Int(cqe.user_data), Int(cqe.res))
        return None

    def _refuse(mut self, result: Int):
        """Take back every unconsumed entry and fail its piece."""
        # This ends, because settling a failed piece queues nothing.
        while True:
            guard case .some(var i) = _unsubmit(self._ring.value()) else:
                return
            self._slots[i].result = result
            self._settle(i)

    def _start(mut self, index: Int):
        """Put the next piece of the first waiting job in a free slot."""
        var i = self._free_slots.pop()
        ref job = self._job(index)
        ref slot = self._slots[i]
        slot.request = index
        slot.dest = job.dest()
        slot.done = job.next
        self._alignment(job.file).split(slot, job.range)
        job.next = slot.end
        job.running += 1
        if job.next == job.range.length:
            _ = _pop_first(self._waiting)
        self._queue(i)

    def _queue(mut self, i: Int):
        """Queue a read of what remains of slot i's piece."""
        guard case .some(ref ring) = self._ring else:
            abort("io_uring ring is missing")
        ref slot = self._slots[i]
        ref job = self._job(slot.request)
        var target = self._alignment(job.file).target(slot, job.range, i)
        var flags = IoUringSqeFlags()
        if not job.file._is_direct() and target.length >= _WORKER_BYTES:
            flags = IoUringSqeFlags.ASYNC
        var sq = ring.sq()
        try:
            # SAFETY: the job keeps its file and buffer until the piece is
            # done, pieces are disjoint, and each slot has its own block.
            _ = (
                Read(
                    sq.__next__(),
                    job.file.fd(),
                    target.address,
                    UInt(target.length),
                )
                .offset(UInt64(target.offset))
                .user_data(UInt64(i))
                .sqe_flags(flags)
            )
        except:
            # Each slot has at most one entry, and the queue has room for all.
            abort("io_uring submission queue is full")

    def _settle(mut self, i: Int):
        """Apply slot i's result. Read on, or free the slot."""
        ref slot = self._slots[i]
        ref job = self._job(slot.request)
        var index = slot.request
        if self._alignment(job.file).absorb(slot, job.range, i):
            # After a failure, only an earlier piece can change the error.
            var useful = slot.done < slot.end
            if case .some(ref failed) = job.failed:
                useful = useful and slot.precedes(failed)
            if useful:
                self._queue(i)
                return
        else:
            var first = True
            if case .some(ref failed) = job.failed:
                first = slot.precedes(failed)
            if first:
                job.failed = slot.copy()
            if job.next < job.range.length:
                # Only the first waiting job is partly started.
                job.next = job.range.length
                _ = _pop_first(self._waiting)
        self._free_slots.append(i)
        job.running -= 1
        if not job.running and job.next == job.range.length:
            self._finished.append(index)

    def _read_next(mut self):
        """Read the first waiting job with pread."""
        var index = _pop_first(self._waiting)
        ref job = self._job(index)
        ref slot = self._slots[0]
        var alignment = self._alignment(job.file)
        slot.request = index
        slot.dest = job.dest()
        while job.next < job.range.length and not job.failed:
            slot.done = job.next
            alignment.split(slot, job.range)
            job.next = slot.end
            while slot.done < slot.end:
                slot.result = _pread(
                    job.file.fd(), alignment.target(slot, job.range, 0)
                )
                if not alignment.absorb(slot, job.range, 0):
                    job.failed = slot.copy()
                    break
        self._finished.append(index)


def _pop_first(mut queue: Deque[Int]) -> Int:
    try:
        return queue.popleft()
    except:
        abort("io_uring job queue is empty")


def _leak[T: Movable](var value: T):
    """Keep a value's memory allocated for the rest of the process."""
    var allocation = alloc(Layout[T](length=1))
    allocation.unsafe_ptr().unsafe_write(value^)
    _ = allocation^.unsafe_leak()
