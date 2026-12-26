"""Synchronous exact reads on a borrowed file, independent of its cursor."""

from std.io.file import FileHandle
from std.os import abort

from .linux_raw.general import __NR_pread64
from .linux_raw.syscall import syscall
from .mojix.ctypes import c_void
from .mojix.errno import Errno
from .mojix.fd import Fd
from .mojix.io_uring import (
    NO_ENTER_ARG,
    _io_uring_enter_result,
)
from .cq import CqPtr
from .op import Read
from .qp import IoUring


@fieldwise_init
struct FileRange(TrivialRegisterPassable):
    """A byte offset from the start of a file and a byte count."""

    var offset: Int
    var length: Int

    def _error(self, reason: String) -> Error:
        return Error(
            t"read at offset {self.offset}, length {self.length}: {reason}"
        )

    @staticmethod
    def total_bytes(requests: Span[FileRange, _]) raises -> Int:
        """Validate every file range and return their checked length sum."""
        var total = 0
        for request in requests:
            if request.offset < 0 or request.length < 0:
                raise request._error("negative offset or length")
            if request.length > Int.max - request.offset:
                raise request._error("end offset overflows Int")
            if request.length > Int.max - total:
                raise request._error("total batch length overflows Int")
            total += request.length
        return total


# Bounds both SQ occupancy and the byte count passed to each kernel operation.
comptime _DEPTH = 32
comptime _CHUNK = 1024 * 1024


comptime _INTERRUPTED = Int(Errno.EINTR.id)


def _advance(request: FileRange, result: Int, mut done: Int) raises:
    match result:
        case count if count > request.length - done:
            raise request._error("completion exceeds remaining bytes")
        case count if count > 0:
            done += count
        case 0:
            raise request._error(String(t"unexpected EOF after {done} bytes"))
        case == _INTERRUPTED:
            pass
        case _:
            raise request._error(String(t"errno {-result}"))


def _pread_exact(
    fd: Fd[_], request: FileRange, dst: MutPointer[UInt8, _]
) raises:
    var done = 0
    while done < request.length:
        var result = syscall[__NR_pread64, Int](
            fd.unsafe_fd(),
            dst.unsafe_offset(done),
            min(request.length - done, _CHUNK),
            Int64(request.offset + done),
        )
        _advance(request, result, done)


comptime _Address = MutPointer[c_void, MutUntrackedOrigin]


struct _Slot(Copyable, Defaultable):
    """One piece of a range, and the result of its last read."""

    var request: Int
    """Index of the range."""
    var done: Int
    """Position within the range of the next byte to read."""
    var end: Int
    """Position within the range where the piece ends."""
    var dest: _Address
    """Destination of the range's first byte."""
    var result: Int
    """Byte count or negated errno."""

    def __init__(out self):
        self.request = 0
        self.done = 0
        self.end = 0
        self.dest = _Address.unsafe_dangling()
        self.result = 0

    def precedes(self, other: Self) -> Bool:
        """Compare positions in request order."""
        if self.request != other.request:
            return self.request < other.request
        return self.done < other.done


struct _Pieces(Defaultable):
    """Splits ranges into pieces of at most _CHUNK bytes, in request order."""

    var request: Int
    """Index of the range that holds the next piece."""
    var start: Int
    """Position within that range where the next piece starts."""
    var before: Int
    """Summed length of the ranges before that one."""

    def __init__(out self):
        self.request = 0
        self.start = 0
        self.before = 0

    def take[
        Dest: def(Int, Int) -> _Address
    ](
        mut self, mut slot: _Slot, requests: Span[FileRange, _], dest: Dest
    ) -> Bool:
        """Put the next piece in the slot, or return False if none is left."""
        while (
            self.request < len(requests)
            and self.start == requests[self.request].length
        ):
            self.before += self.start
            self.start = 0
            self.request += 1
        guard self.request < len(requests) else:
            return False
        slot.request = self.request
        slot.dest = dest(self.request, self.before)
        slot.done = self.start
        self.start += min(_CHUNK, requests[self.request].length - self.start)
        slot.end = self.start
        return True


def _enter(ring: IoUring[], pending: UInt32) -> Int64:
    """Submit the pending entries and wait until a completion is available."""
    return _io_uring_enter_result(ring.fd, pending, 1, .GETEVENTS, NO_ENTER_ARG)


def _pread_many(
    fd: Fd[_], requests: Span[FileRange, _], dst: MutSpan[UInt8, _]
) raises:
    var cursor = 0
    for request in requests:
        if request.length:
            _pread_exact(fd, request, dst.unsafe_ptr().unsafe_offset(cursor))
        cursor += request.length


struct _Batch[depth: Int](Movable):
    """Reusable queue slots. No destination is used after a call.

    Each slot reads one piece of at most _CHUNK bytes. A long range spreads
    over many slots. A slot takes the next piece in request order as soon as
    its own finishes, without waiting for the others.

    Parameters:
        depth: The number of slots, at most the ring's submission entries.
    """

    var _slots: Array[_Slot, Self.depth]
    var _failed: Optional[_Slot]
    """The first failure in request order."""
    var _wait_error: Int64
    """Negated errno of the first failed wait, or zero."""

    def __init__(out self):
        self._slots = Array[_Slot, Self.depth](fill=_Slot())
        self._failed = None
        self._wait_error = 0

    def read[
        Dest: def(Int, Int) -> _Address,
        //,
        enter: def(IoUring[], UInt32) thin -> Int64 = _enter,
    ](
        mut self,
        mut ring: IoUring[],
        fd: Fd[_],
        requests: Span[FileRange, _],
        dest: Dest,
    ) raises:
        """Read every range. The caller has validated them.

        dest maps a range's index, and the summed length of the ranges before
        it, to storage that holds the whole range and outlives this call.
        """
        self._run[enter](ring, fd, requests, dest)
        if self._wait_error:
            raise Error(t"io_uring completion wait: errno {-self._wait_error}")
        if case .some(ref slot) = self._failed:
            _advance(requests[slot.request], slot.result, slot.done)

    def _run[
        Dest: def(Int, Int) -> _Address,
        //,
        enter: def(IoUring[], UInt32) thin -> Int64,
    ](
        mut self,
        mut ring: IoUring[],
        fd: Fd[_],
        requests: Span[FileRange, _],
        dest: Dest,
    ):
        """Read until every piece is done, or record why not.

        This must not raise, because the kernel writes to the destinations
        until the last submitted read completes.
        """
        self._failed = None
        self._wait_error = 0
        var pieces = _Pieces()
        # Slots whose read is queued or submitted.
        var active = 0
        while active < Self.depth and pieces.take(
            self._slots[active], requests, dest
        ):
            self._queue(ring, fd, requests, active)
            active += 1

        while active:
            var pending = ring._sq.flush()
            ring._cq.sync_tail()
            if pending or not ring._cq:
                active -= self._enter_once[enter](ring, pending)
                ring._cq.sync_tail()
            for cqe in CqPtr(ring._cq):
                var i = Int(cqe.user_data)
                self._slots[i].result = Int(cqe.res)
                if self._settle(i, requests) or (
                    not self._failed
                    and not self._wait_error
                    and pieces.take(self._slots[i], requests, dest)
                ):
                    self._queue(ring, fd, requests, i)
                else:
                    active -= 1

    def _queue(
        self,
        mut ring: IoUring[],
        fd: Fd[_],
        requests: Span[FileRange, _],
        i: Int,
    ):
        """Queue a read of what remains of slot i's piece."""
        ref slot = self._slots[i]
        var sq = ring.sq()
        try:
            # SAFETY: pieces are disjoint and lie within storage that dest
            # keeps alive. _run returns only once every read has completed.
            _ = (
                Read(
                    sq.__next__(),
                    fd,
                    slot.dest.unsafe_offset(slot.done),
                    UInt(slot.end - slot.done),
                )
                .offset(UInt64(requests[slot.request].offset + slot.done))
                .user_data(UInt64(i))
            )
        except:
            # Each slot has at most one entry, and the queue has room for all.
            abort("io_uring submission queue is full")

    def _enter_once[
        enter: def(IoUring[], UInt32) thin -> Int64
    ](mut self, mut ring: IoUring[], pending: UInt32) -> Int:
        """Submit and wait once. Return how many slots failed to submit."""
        # This ring has one submitter and no SQPOLL. After enter returns the
        # kernel head is authoritative, including after a partial submission.
        var rc = enter(ring, pending)
        var left = ring._sq.flush()
        if rc == 0 and pending and left == pending:
            # No SQPOLL worker can advance this queue independently. Avoid
            # retrying the same entries forever on a zero-progress return.
            rc = Int64(Errno.EIO.id)
        guard rc < 0 and rc != Int64(Errno.EINTR.id) else:
            return 0
        guard left else:
            if not self._wait_error:
                self._wait_error = rc
            return 0
        # Only this thread can consume the published SQEs. Retract the
        # unconsumed ones and record the error for each of their slots.
        for entry in range(left):
            var index = (ring._sq.sqe_head + entry) & ring._sq.ring_mask
            var i = Int(ring._sq.sqes[unsafe_offset=index].user_data)
            self._slots[i].result = Int(rc)
            self._fail(i)
        ring._sq.sqe_tail = ring._sq.sqe_head
        ring._sq.sync_tail()
        return Int(left)

    def _settle(mut self, i: Int, requests: Span[FileRange, _]) -> Bool:
        """Record slot i's result. Return whether to read on in its piece."""
        ref slot = self._slots[i]
        var length = requests[slot.request].length
        match slot.result:
            case count if 0 < count <= length - slot.done:
                slot.done += count
            case == _INTERRUPTED:
                pass
            case _:
                self._fail(i)
                return False
        guard slot.done < slot.end and not self._wait_error else:
            return False
        # After a failure, only an earlier piece can change what is raised.
        # It may also be short because the file ends there.
        guard case .some(ref failed) = self._failed else:
            return True
        return slot.precedes(failed)

    def _fail(mut self, i: Int):
        """Keep slot i's failure if it is the first in request order."""
        if case .some(ref failed) = self._failed:
            guard self._slots[i].precedes(failed) else:
                return
        self._failed = self._slots[i].copy()


struct PositionedReader(Movable):
    """Reusable exact reader over a private ring, or pread where requested."""

    var _ring: Optional[IoUring[]]
    var _fallback_reason: Optional[String]
    var _batch: _Batch[_DEPTH]

    def __init__(out self, *, allow_fallback: Bool = False) raises:
        """Set up a ring.

        Args:
            allow_fallback: Use pread if ring setup fails, and record why in
                fallback_reason(). Otherwise that failure raises.
        """
        self._batch = _Batch[_DEPTH]()
        self._fallback_reason = None
        try:
            self._ring = IoUring[](sq_entries=_DEPTH)
        except err:
            guard allow_fallback else:
                raise Error(
                    t"io_uring setup failed: {err}. Pass allow_fallback=True to"
                    t" use pread instead"
                )
            self._ring = None
            self._fallback_reason = String(err)

    @staticmethod
    def synchronous() -> Self:
        """Use pread explicitly, including on a host that permits io_uring."""
        return Self(_ring=None)

    def __init__(out self, *, _ring: NoneType):
        self._ring = None
        self._fallback_reason = None
        self._batch = _Batch[_DEPTH]()

    def fallback_reason(self) -> Optional[String]:
        """Return the setup error if this reader fell back to pread."""
        return self._fallback_reason.copy()

    def method(self) -> StaticString:
        """Return the backend selected when this reader was opened."""
        return "uring" if self._ring else "pread"

    def read_into_at(
        mut self, file: FileHandle, offset: Int, dst: MutSpan[UInt8, _]
    ) raises:
        """Fill the entire destination, leaving the file cursor unchanged."""
        var requests: Array[FileRange, 1] = [FileRange(offset, len(dst))]
        self.read_many_into_at(file, Span(requests), dst)

    def read_many_into_at(
        mut self,
        file: FileHandle,
        requests: Span[FileRange, _],
        dst: MutSpan[UInt8, _],
    ) raises:
        """Concatenate exact reads into an equally sized caller-owned span.

        Validate the whole batch before writing. A file error can leave
        partial bytes in dst. Every submitted read has retired on return,
        even on an error, so the caller may immediately reuse its storage.
        """
        if FileRange.total_bytes(requests) != len(dst):
            raise Error("Destination length differs from total batch length")
        guard len(dst) else:
            return
        var fd = Fd.borrow(file)
        guard case .some(ref ring) = self._ring else:
            _pread_many(fd, requests, dst)
            return
        var base = dst.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()

        def packed(index: Int, before: Int) {imm base} -> _Address:
            return base.unsafe_offset(before)

        self._batch.read(ring, fd, requests, packed)

    def read_exact_at(
        mut self, file: FileHandle, offset: Int, length: Int
    ) raises -> List[UInt8]:
        """Read length bytes starting at offset without seeking the file."""
        var results = self.read_many_exact_at(file, [FileRange(offset, length)])
        return results.pop()

    def read_many_exact_at(
        mut self, file: FileHandle, requests: List[FileRange]
    ) raises -> List[List[UInt8]]:
        """Accept a list or a list literal, including an empty batch."""
        return self.read_many_exact_at(file, Span(requests))

    def read_many_exact_at(
        mut self, file: FileHandle, requests: Span[FileRange, _]
    ) raises -> List[List[UInt8]]:
        """Read independent ranges into owned buffers in request order."""
        _ = FileRange.total_bytes(requests)

        # Materialize every allocation before writing its address to an SQE.
        def allocate(i: Int) {imm requests} -> List[UInt8]:
            return List[UInt8](length=requests[i].length, fill=0)

        var buffers = List[List[UInt8]](
            length=len(requests), fill_with=allocate
        )
        var fd = Fd.borrow(file)
        if case .some(ref ring) = self._ring:

            def separate(index: Int, before: Int) {imm buffers} -> _Address:
                return (
                    buffers[index]
                    .unsafe_ptr()
                    .unsafe_mut_cast[True]()
                    .unsafe_origin_cast[MutUntrackedOrigin]()
                )

            self._batch.read(ring, fd, requests, separate)
        else:
            for i in range(len(requests)):
                _pread_exact(fd, requests[i], buffers[i].unsafe_ptr())
        return buffers^
