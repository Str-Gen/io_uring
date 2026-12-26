"""Synchronous exact writes to a borrowed file, independent of its cursor."""

from std.io.file import FileHandle

from .direct import _BOUNCE, DirectFile
from .file_range import FileRange
from .mojix.fd import Fd
from .positioned import (
    _DEPTH,
    _Address,
    _Alignment,
    _appends,
    _Backend,
    _Batch,
    _sync,
    _transfer_many,
)


struct PositionedWriter(Movable):
    """Reusable exact writer over a private ring, or pwrite where requested.

    Each call writes every byte or raises. After an error, any part of any
    range may have been written. Ranges are written in no particular order, so
    if two in one call overlap, either may win.

    A finished write may not be on disk yet. See sync.
    """

    var _backend: _Backend
    var _batch: _Batch[writes=True]

    def __init__(
        out self, *, depth: Int = _DEPTH, allow_fallback: Bool = False
    ) raises:
        """Set up a ring.

        Args:
            depth: The most pieces to write at once.
            allow_fallback: Use pwrite if ring setup fails, and record why in
                fallback_reason(). Otherwise that failure raises.
        """
        self = Self(
            _backend=_Backend(depth=depth, allow_fallback=allow_fallback)
        )

    @staticmethod
    def synchronous() -> Self:
        """Use pwrite explicitly, including on a host that permits io_uring."""
        return Self(_backend=_Backend())

    def __init__(out self, *, var _backend: _Backend):
        self._batch = _Batch[writes=True](_backend.depth)
        self._backend = _backend^

    def fallback_reason(self) -> Optional[String]:
        """Return the setup error if this writer fell back to pwrite."""
        return self._backend.fallback_reason.copy()

    def method(self) -> StaticString:
        """Return "uring" or "pwrite"."""
        return self._backend.method(otherwise="pwrite")

    def write_from_at(
        mut self, file: FileHandle, offset: Int, src: ImmSpan[UInt8, _]
    ) raises:
        """Write all of src at offset, leaving the file cursor unchanged."""
        var requests: Array[FileRange, 1] = [FileRange(offset, len(src))]
        self.write_many_from_at(file, Span(requests), src)

    def write_many_from_at(
        mut self,
        file: FileHandle,
        requests: Span[FileRange, _],
        src: ImmSpan[UInt8, _],
    ) raises:
        """Write consecutive parts of src to the ranges, in request order.

        src must be as long as all ranges together. Every range is checked
        before anything is written. Every submitted write has retired on
        return, even on an error, so the caller may immediately change src.

        Raises:
            If a write fails, or if the file is in append mode, where Linux
            ignores the offset.
        """
        if _appends(Fd.borrow(file)):
            raise Error("cannot write at an offset in append mode")
        self._write(Fd.borrow(file), requests, src, _Alignment[False]())

    def write_from_at(
        mut self, file: DirectFile, offset: Int, src: ImmSpan[UInt8, _]
    ) raises:
        """Write all of src at offset, bypassing the page cache if possible."""
        var requests: Array[FileRange, 1] = [FileRange(offset, len(src))]
        self.write_many_from_at(file, Span(requests), src)

    def write_many_from_at(
        mut self,
        file: DirectFile,
        requests: Span[FileRange, _],
        src: ImmSpan[UInt8, _],
    ) raises:
        """Write consecutive parts of src to the ranges, in request order.

        This behaves like the overload for an ordinary file, except that every
        range must satisfy file.is_aligned with its part of src.
        """
        _ = FileRange._total_bytes[True](requests)
        var address = Int(src.unsafe_ptr())
        for request in requests:
            if request.length > Int.max - _BOUNCE - request.offset:
                raise request._error("end offset overflows Int", writes=True)
            if request.length and not file._is_aligned(request, address):
                raise request._error("not aligned for direct I/O", writes=True)
            address += request.length
        var alignment = _Alignment[True](
            file.offset_alignment(),
            file.memory_alignment(),
            _Address.unsafe_dangling(),
        )
        self._write(file._borrow(), requests, src, alignment)

    def sync(self, file: FileHandle, *, data_only: Bool = False) raises:
        """Flush the file to disk.

        A new file's name is on disk only after its directory is flushed too.

        Args:
            file: The file to flush.
            data_only: Skip metadata that reading the data doesn't need, such
                as the modification time.

        Raises:
            If flushing fails. Don't retry: the kernel may have dropped the
            data, and a second call can then succeed without it.
        """
        _sync(Fd.borrow(file), data_only)

    def sync(self, file: DirectFile, *, data_only: Bool = False) raises:
        """Flush the file to disk, which direct writes need as well."""
        _sync(file._borrow(), data_only)

    def _write(
        mut self,
        fd: Fd[_],
        requests: Span[FileRange, _],
        src: ImmSpan[UInt8, _],
        alignment: _Alignment[_],
    ) raises:
        if FileRange._total_bytes[True](requests) != len(src):
            raise Error("Source length differs from total batch length")
        guard len(src) else:
            return
        # SAFETY: writes only read from this memory.
        var base = (
            src.unsafe_ptr()
            .unsafe_mut_cast[True]()
            .unsafe_origin_cast[MutUntrackedOrigin]()
        )

        def packed(index: Int, before: Int) {imm base} -> _Address:
            return base.unsafe_offset(before)

        if case .some(ref ring) = self._backend.ring:
            self._batch.run(ring, fd, requests, packed, alignment)
        else:
            _transfer_many[writes=True](fd, requests, alignment, packed)
