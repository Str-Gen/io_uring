"""Exact reads and writes on a borrowed file, independent of its cursor."""

from std.io.file import FileHandle
from std.memory import unsafe_memcpy
from std.os import abort

from .linux_raw.general import (
    __NR_fcntl,
    __NR_fdatasync,
    __NR_fsync,
    __NR_pread64,
    __NR_pwrite64,
    F_GETFL,
    O_APPEND,
)
from .linux_raw.syscall import syscall
from .mojix.ctypes import c_void
from .mojix.errno import Errno
from .mojix.fd import Fd
from .mojix.io_uring import (
    NO_ENTER_ARG,
    IoUringSqeFlags,
    _io_uring_enter_result,
)
from .cq import CqPtr
from .direct import _BOUNCE, AlignedBuffer, DirectFile
from .file_range import FileRange
from .op import Read, Write
from .params import SQ_ENTRIES_MAX
from .qp import IoUring


# Bounds both SQ occupancy and the byte count passed to each kernel operation.
comptime _DEPTH = 32
comptime _CHUNK = 1024 * 1024
# A 970 EVO reads larger pieces at scattered offsets much more slowly, at queue
# depths from 8 to 32. For buffered reads the best size varied between drives.
comptime _DIRECT_CHUNK = 512 * 1024


comptime _INTERRUPTED = Int(Errno.EINTR.id)


def _advance[
    writes: Bool = False
](request: FileRange, result: Int, mut done: Int) raises:
    """Add a result to done, or raise what it means."""
    match result:
        case count if count > request.length - done:
            raise request._error(
                "completion exceeds remaining bytes", writes=writes
            )
        case count if count > 0:
            done += count
        case 0:
            # A write has no end of file to reach. Retrying could go on forever.
            var reason = "no progress" if writes else "unexpected EOF"
            raise request._error(
                String(t"{reason} after {done} bytes"), writes=writes
            )
        case == _INTERRUPTED:
            pass
        case _:
            raise request._error(String(t"errno {-result}"), writes=writes)


# Mutable for writes too, which only read from it.
comptime _Address = MutPointer[c_void, MutUntrackedOrigin]


struct _Slot(Copyable, Defaultable):
    """One piece of a range, and the result of its last read."""

    var request: Int
    """Index of the range."""
    var done: Int
    """Position within the range of the next byte to read."""
    var end: Int
    """Position within the range where the piece ends."""
    var bounced: Bool
    """Whether the piece is read into the slot's block and then copied."""
    var dest: _Address
    """Destination of the range's first byte."""
    var result: Int
    """Byte count or negated errno."""

    def __init__(out self):
        self.request = 0
        self.done = 0
        self.end = 0
        self.bounced = False
        self.dest = _Address.unsafe_dangling()
        self.result = 0

    def precedes(self, other: Self) -> Bool:
        """Compare positions in request order."""
        if self.request != other.request:
            return self.request < other.request
        return self.done < other.done


@fieldwise_init
struct _Target(TrivialRegisterPassable):
    """The arguments of one read or write."""

    var address: _Address
    var offset: Int
    var length: Int


struct _Alignment[direct: Bool](TrivialRegisterPassable):
    """What the kernel requires of each read, and how to meet it.

    An ordinary file (`direct=False`) requires nothing, and costs nothing here.

    A piece that is aligned is read in place. Otherwise the aligned blocks
    around it are read into the slot's part of `bounce`, and copied from there.
    """

    var offset: Int
    """Alignment of offsets and lengths, which divides _BOUNCE."""
    var memory: Int
    """Alignment of addresses, which divides `offset`."""
    var bounce: _Address
    """_BOUNCE aligned bytes per slot, or dangling if every range is aligned."""
    var chunk: Int
    """The most bytes in a piece that is read in place."""

    def __init__(out self) where not Self.direct:
        self.offset = 1
        self.memory = 1
        self.bounce = _Address.unsafe_dangling()
        self.chunk = _CHUNK

    def __init__(
        out self,
        offset: Int,
        memory: Int,
        bounce: _Address,
        chunk: Int = _DIRECT_CHUNK,
    ) where Self.direct:
        self.offset = offset
        self.memory = memory
        self.bounce = bounce
        self.chunk = chunk

    @inline(.always)
    def floor(self, position: Int) -> Int:
        comptime if not Self.direct:
            return position
        return position & -self.offset

    @inline(.always)
    def ceil(self, position: Int) -> Int:
        comptime if not Self.direct:
            return position
        return (position + self.offset - 1) & -self.offset

    @inline(.always)
    def split(self, mut slot: _Slot, request: FileRange):
        """Choose the end of the piece that starts at slot.done."""
        comptime if not Self.direct:
            slot.end = slot.done + min(_CHUNK, request.length - slot.done)
            return
        var start = request.offset + slot.done
        var stop = request.offset + request.length
        var address = Int(slot.dest) + slot.done
        var fits = start == self.floor(start) and not (
            address & (self.memory - 1)
        )
        # Read a small range at once, even if only its end is misaligned.
        if fits and (stop == self.floor(stop) or stop - start > _BOUNCE):
            slot.bounced = False
            stop = min(start + self.chunk, self.floor(stop))
        else:
            slot.bounced = True
            var block = self.floor(start)
            if self.ceil(stop) - block > _BOUNCE:
                var next = self.ceil(start)
                if next != start and not (
                    (address + next - start) & (self.memory - 1)
                ):
                    # The rest of the range can be read in place.
                    stop = next
                else:
                    stop = block + _BOUNCE
        slot.end = stop - request.offset

    @inline(.always)
    def target(self, slot: _Slot, request: FileRange, i: Int) -> _Target:
        """Return the read that continues slot i's piece.

        After a short read this may start before slot.done, to stay aligned.
        """
        var first = self.floor(request.offset + slot.done)
        var last = self.ceil(request.offset + slot.end)
        # SAFETY: a piece that isn't bounced starts and ends aligned, so these
        # bounds stay within it. A bounced one spans at most _BOUNCE bytes.
        var address = self.bounce.unsafe_offset(i * _BOUNCE) if (
            Self.direct and slot.bounced
        ) else slot.dest.unsafe_offset(first - request.offset)
        return _Target(address, first, last - first)

    @inline(.always)
    def absorb(self, mut slot: _Slot, request: FileRange, i: Int) -> Bool:
        """Apply slot.result to the piece. Return False if the read failed."""
        match slot.result:
            case count if count > 0:
                var target = self.target(slot, request, i)
                if count > target.length:
                    # Reported by _advance.
                    slot.result = Int.max
                    return False
                var reached = min(
                    target.offset + count - request.offset, slot.end
                )
                if reached <= slot.done:
                    # Only the end of the file stops a read within a block, and
                    # a write that keeps stopping there makes no progress.
                    slot.result = 0
                    return False
                if Self.direct and slot.bounced:
                    unsafe_memcpy(
                        dest=slot.dest.unsafe_offset(slot.done),
                        src=target.address.unsafe_offset(
                            request.offset + slot.done - target.offset
                        ),
                        count=reached - slot.done,
                    )
                slot.done = reached
                return True
            case == _INTERRUPTED:
                return True
            case _:
                return False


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
        mut self,
        mut slot: _Slot,
        requests: Span[FileRange, _],
        alignment: _Alignment[_],
        dest: Dest,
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
        alignment.split(slot, requests[self.request])
        self.start = slot.end
        return True


def _enter(ring: IoUring[], pending: UInt32) -> Int64:
    """Submit the pending entries and wait until a completion is available."""
    return _io_uring_enter_result(ring.fd, pending, 1, .GETEVENTS, NO_ENTER_ARG)


def _unsubmit(mut ring: IoUring[]) -> Optional[Int]:
    """Take back the newest entry the kernel hasn't consumed.

    Return its user_data, or None if there is none. Only the thread that owns
    the ring can consume published entries, because there is no SQPOLL.
    """
    guard ring._sq.flush() else:
        return None
    ring._sq.sqe_tail -= 1
    ring._sq.sync_tail()
    var index = ring._sq.sqe_tail & ring._sq.ring_mask
    return Int(ring._sq.sqes[unsafe_offset=index].user_data)


def _prepare[
    writes: Bool
](
    mut ring: IoUring[],
    fd: Fd[_],
    target: _Target,
    slot: Int,
    flags: IoUringSqeFlags = IoUringSqeFlags(),
):
    """Queue one read or write, whose completion carries the slot.

    The file and the target's memory must outlive the operation.
    """
    var sq = ring.sq()
    try:
        ref entry = sq.__next__()
        var length = UInt(target.length)
        comptime if writes:
            _ = (
                Write(entry, fd, target.address, length)
                .offset(UInt64(target.offset))
                .user_data(UInt64(slot))
                .sqe_flags(flags)
            )
        else:
            _ = (
                Read(entry, fd, target.address, length)
                .offset(UInt64(target.offset))
                .user_data(UInt64(slot))
                .sqe_flags(flags)
            )
    except:
        # Each slot has at most one entry, and the queue has room for all.
        abort("io_uring submission queue is full")


def _transfer[writes: Bool](fd: Fd[_], target: _Target) -> Int:
    """Read or write once. Return the byte count or negated errno."""
    comptime number = __NR_pwrite64 if writes else __NR_pread64
    return syscall[number, Int](
        fd.unsafe_fd(), target.address, target.length, Int64(target.offset)
    )


def _appends(fd: Fd[_]) -> Bool:
    """Return whether writes ignore their offset and go to the end."""
    var flags = syscall[__NR_fcntl, Int, uses_memory=False](
        fd.unsafe_fd(), F_GETFL, 0
    )
    return flags >= 0 and Bool(flags & O_APPEND)


def _sync(fd: Fd[_], data_only: Bool) raises:
    """Flush a file once. After a failure the unwritten data may be lost."""
    var rc: Int
    if data_only:
        rc = syscall[__NR_fdatasync, Int](fd.unsafe_fd())
    else:
        rc = syscall[__NR_fsync, Int](fd.unsafe_fd())
    if rc < 0:
        raise Error(
            t"sync failed: errno {-rc}. Earlier writes may be lost, even if a"
            t" later sync succeeds"
        )


struct _Backend(Movable):
    """A ring, or the reason to use pread and pwrite instead."""

    var ring: Optional[IoUring[]]
    var depth: Int
    """The number of slots."""
    var fallback_reason: Optional[String]

    def __init__(out self, *, depth: Int, allow_fallback: Bool) raises:
        if depth < 1 or depth > SQ_ENTRIES_MAX:
            raise Error(t"depth {depth} is not from 1 through {SQ_ENTRIES_MAX}")
        self.depth = depth
        self.fallback_reason = None
        try:
            self.ring = IoUring[](sq_entries=UInt32(depth))
        except err:
            guard allow_fallback else:
                raise Error(
                    t"io_uring setup failed: {err}. Pass allow_fallback=True to"
                    t" use pread and pwrite instead"
                )
            self.ring = None
            self.depth = 1
            self.fallback_reason = String(err)

    def __init__(out self):
        """Use pread and pwrite without trying to set up a ring."""
        self.ring = None
        self.depth = 1
        self.fallback_reason = None

    def method(self, *, otherwise: StaticString) -> StaticString:
        return "uring" if self.ring else otherwise


def _transfer_many[
    Dest: def(Int, Int) -> _Address, //, writes: Bool = False
](
    fd: Fd[_],
    requests: Span[FileRange, _],
    alignment: _Alignment[_],
    dest: Dest,
) raises:
    """Transfer one piece at a time without a ring. See _Batch.run."""
    var pieces = _Pieces()
    var slot = _Slot()
    while pieces.take(slot, requests, alignment, dest):
        var request = requests[slot.request]
        while slot.done < slot.end:
            slot.result = _transfer[writes](
                fd, alignment.target(slot, request, 0)
            )
            if not alignment.absorb(slot, request, 0):
                _advance[writes](request, slot.result, slot.done)


struct _Batch[writes: Bool = False](Movable):
    """Reusable queue slots. No memory of the caller is used after a call.

    Each slot transfers one piece of at most _CHUNK bytes. A long range spreads
    over many slots. A slot takes the next piece in request order as soon as
    its own finishes, without waiting for the others.

    Parameters:
        writes: Whether to write the ranges instead of reading them.
    """

    var _slots: List[_Slot]
    """At most as many as the ring has submission entries."""
    var _failed: Optional[_Slot]
    """The first failure in request order."""
    var _wait_error: Int64
    """Negated errno of the first failed wait, or zero."""

    def __init__(out self, depth: Int):
        self._slots = List[_Slot](length=depth, fill=_Slot())
        self._failed = None
        self._wait_error = 0

    def run[
        Dest: def(Int, Int) -> _Address,
        //,
        enter: def(IoUring[], UInt32) thin -> Int64 = _enter,
    ](
        mut self,
        mut ring: IoUring[],
        fd: Fd[_],
        requests: Span[FileRange, _],
        dest: Dest,
        alignment: _Alignment[_] = _Alignment[False](),
    ) raises:
        """Transfer every range. The caller has validated them.

        dest maps a range's index, and the summed length of the ranges before
        it, to storage that holds the whole range and outlives this call.
        Writes only read from it.
        """
        self._run[enter](ring, fd, requests, dest, alignment)
        if self._wait_error:
            raise Error(t"io_uring completion wait: errno {-self._wait_error}")
        if case .some(ref slot) = self._failed:
            _advance[Self.writes](
                requests[slot.request], slot.result, slot.done
            )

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
        alignment: _Alignment[_],
    ):
        """Transfer until every piece is done, or record why not.

        This must not raise, because the kernel uses the caller's memory until
        the last submitted operation completes.
        """
        self._failed = None
        self._wait_error = 0
        var pieces = _Pieces()
        # Slots whose piece is queued or submitted.
        var active = 0
        while active < len(self._slots) and pieces.take(
            self._slots[active], requests, alignment, dest
        ):
            self._queue(ring, fd, requests, alignment, active)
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
                if self._settle(i, requests, alignment) or (
                    not self._failed
                    and not self._wait_error
                    and pieces.take(self._slots[i], requests, alignment, dest)
                ):
                    self._queue(ring, fd, requests, alignment, i)
                else:
                    active -= 1

    def _queue(
        self,
        mut ring: IoUring[],
        fd: Fd[_],
        requests: Span[FileRange, _],
        alignment: _Alignment[_],
        i: Int,
    ):
        """Queue what remains of slot i's piece."""
        ref slot = self._slots[i]
        # SAFETY: pieces are disjoint and lie within storage that dest keeps
        # alive, and each slot has its own bounce block. _run returns only once
        # every operation has completed.
        _prepare[Self.writes](
            ring, fd, alignment.target(slot, requests[slot.request], i), i
        )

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
        while True:
            guard case .some(var i) = _unsubmit(ring) else:
                break
            self._slots[i].result = Int(rc)
            self._fail(i)
        return Int(left)

    def _settle(
        mut self, i: Int, requests: Span[FileRange, _], alignment: _Alignment[_]
    ) -> Bool:
        """Record slot i's result. Return whether its piece goes on."""
        ref slot = self._slots[i]
        if not alignment.absorb(slot, requests[slot.request], i):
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

    var _backend: _Backend
    var _batch: _Batch[]
    var _bounce: Optional[AlignedBuffer]
    """Blocks for misaligned direct reads, allocated when first needed."""

    def __init__(
        out self, *, depth: Int = _DEPTH, allow_fallback: Bool = False
    ) raises:
        """Set up a ring.

        Args:
            depth: The most pieces to read at once. Fast drives need more than
                32 to reach their peak with small reads.
            allow_fallback: Use pread if ring setup fails, and record why in
                fallback_reason(). Otherwise that failure raises.
        """
        self = Self(
            _backend=_Backend(depth=depth, allow_fallback=allow_fallback)
        )

    @staticmethod
    def synchronous() -> Self:
        """Use pread explicitly, including on a host that permits io_uring."""
        return Self(_backend=_Backend())

    def __init__(out self, *, var _backend: _Backend):
        self._batch = _Batch(_backend.depth)
        self._backend = _backend^
        self._bounce = None

    def fallback_reason(self) -> Optional[String]:
        """Return the setup error if this reader fell back to pread."""
        return self._backend.fallback_reason.copy()

    def method(self) -> StaticString:
        """Return the backend selected when this reader was opened."""
        return self._backend.method(otherwise="pread")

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
        self._read_packed(Fd.borrow(file), requests, dst, _Alignment[False]())

    def read_into_at(
        mut self, file: DirectFile, offset: Int, dst: MutSpan[UInt8, _]
    ) raises:
        """Fill the entire destination, bypassing the page cache if possible."""
        var requests: Array[FileRange, 1] = [FileRange(offset, len(dst))]
        self.read_many_into_at(file, Span(requests), dst)

    def read_many_into_at(
        mut self,
        file: DirectFile,
        requests: Span[FileRange, _],
        dst: MutSpan[UInt8, _],
    ) raises:
        """Concatenate exact direct reads into an equally sized span.

        This behaves like the overload for an ordinary file. Ranges that don't
        satisfy file.is_aligned are copied through a buffer that this reader
        allocates when first needed and keeps, of 128 KiB times its depth.
        """
        var total = FileRange.total_bytes(requests)
        var address = Int(dst.unsafe_ptr())
        var aligned = True
        for request in requests:
            if request.offset + request.length > Int.max - _BOUNCE:
                raise request._error("end offset overflows Int")
            if request.length and not file._is_aligned(request, address):
                aligned = False
            address += request.length
        var alignment = _Alignment[True](
            file.offset_alignment(),
            file.memory_alignment(),
            _Address.unsafe_dangling(),
        )
        if not aligned and total == len(dst):
            alignment.bounce = self._bounce_blocks(file.memory_alignment())
        self._read_packed(file._borrow(), requests, dst, alignment)

    def _bounce_blocks(mut self, alignment: Int) raises -> _Address:
        """Return _BOUNCE aligned bytes for each read that can be in flight."""
        var length = _BOUNCE * self._backend.depth
        var usable = False
        if case .some(ref buffer) = self._bounce:
            var address = Int(buffer.span().unsafe_ptr())
            usable = address & (alignment - 1) == 0
        if not usable:
            self._bounce = AlignedBuffer(length, alignment=max(alignment, 4096))
        guard case .some(ref buffer) = self._bounce else:
            abort("unreachable")
        # SAFETY: the reader owns the blocks, and replaces them only here, when
        # no read is in flight.
        return (
            buffer.span().unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        )

    def _read_packed(
        mut self,
        fd: Fd[_],
        requests: Span[FileRange, _],
        dst: MutSpan[UInt8, _],
        alignment: _Alignment[_],
    ) raises:
        if FileRange.total_bytes(requests) != len(dst):
            raise Error("Destination length differs from total batch length")
        guard len(dst) else:
            return
        var base = dst.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()

        def packed(index: Int, before: Int) {imm base} -> _Address:
            return base.unsafe_offset(before)

        if case .some(ref ring) = self._backend.ring:
            self._batch.run(ring, fd, requests, packed, alignment)
        else:
            _transfer_many(fd, requests, alignment, packed)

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

        def separate(index: Int, before: Int) {imm buffers} -> _Address:
            return (
                buffers[index]
                .unsafe_ptr()
                .unsafe_mut_cast[True]()
                .unsafe_origin_cast[MutUntrackedOrigin]()
            )

        if case .some(ref ring) = self._backend.ring:
            self._batch.run(ring, fd, requests, separate)
        else:
            _transfer_many(fd, requests, _Alignment[False](), separate)
        return buffers^
