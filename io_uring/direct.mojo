"""Files opened for direct I/O, and memory aligned for it."""

from std.ffi import external_call
from std.os import PathLike

from .file_range import FileRange
from .linux_raw.general import (
    __NR_openat,
    __NR_statx,
    AT_EMPTY_PATH,
    AT_FDCWD,
    O_CLOEXEC,
    O_CREAT,
    O_DIRECT,
    O_RDONLY,
    O_RDWR,
    STATX_DIOALIGN,
    statx,
)
from .linux_raw.syscall import syscall
from .mojix.errno import Errno
from .mojix.fd import Fd, OwnedFd

comptime _FALLBACK_ALIGNMENT = 4096
# Misaligned ranges are read in blocks of this size, which must therefore be a
# multiple of the alignment.
comptime _BOUNCE = 128 * 1024


def _is_power_of_two(value: Int) -> Bool:
    return value > 0 and value & (value - 1) == 0


def _page_size() -> Int:
    comptime _SC_PAGESIZE = Int32(30)
    return external_call["sysconf", Int](_SC_PAGESIZE)


struct DirectFile(Movable):
    """A file opened with O_DIRECT, which bypasses the page cache.

    The kernel then requires aligned offsets, lengths and memory. A
    PositionedReader accepts any range of this file and aligns the requests it
    sends. Ranges that satisfy is_aligned are read straight into your memory,
    others through a buffer in the reader. Writes must satisfy is_aligned,
    because padding them would overwrite neighboring bytes.

    Some filesystems still use the page cache for some direct reads. btrfs does
    so for compressed files, for example.
    """

    var _fd: OwnedFd[]
    var _memory: Int
    var _offset: Int

    def __init__[
        Path: PathLike
    ](out self, path: Path, *, writable: Bool = False) raises:
        """Open a file, or raise if it doesn't support O_DIRECT.

        Args:
            path: Path of the file.
            writable: Open the file for reading and writing, and create it if
                it doesn't exist. This never truncates it. If the filesystem
                refuses O_DIRECT, a new empty file can stay behind.
        """
        var name = path.__fspath__()
        var terminated = List[UInt8](name.as_bytes())
        terminated.append(0)
        var result = syscall[__NR_openat, Int](
            AT_FDCWD,
            terminated.unsafe_ptr(),
            (O_RDWR | O_CREAT if writable else O_RDONLY) | O_DIRECT | O_CLOEXEC,
            0o666,
        )
        if result == Int(Errno.EINVAL.id):
            raise Error(t"{name} doesn't support O_DIRECT")
        if result < 0:
            raise Error(t"cannot open {name} with O_DIRECT: errno {-result}")
        # SAFETY: openat returned this descriptor, and nothing else has it.
        self._fd = OwnedFd[](unsafe_fd=Int32(result))

        var info = statx()
        var empty: StaticString = ""
        var rc = syscall[__NR_statx, Int](
            self._fd.unsafe_fd(),
            empty.unsafe_ptr(),
            AT_EMPTY_PATH,
            STATX_DIOALIGN,
            Pointer(to=info),
        )
        if rc == 0 and info.stx_mask & UInt32(STATX_DIOALIGN):
            if info.stx_dio_offset_align == 0:
                raise Error(t"{name} doesn't support O_DIRECT")
            self._memory = Int(info.stx_dio_mem_align)
            # Reads advance by this much in the file and in memory alike.
            self._offset = max(Int(info.stx_dio_offset_align), self._memory)
        else:
            self._memory = max(_page_size(), _FALLBACK_ALIGNMENT)
            self._offset = self._memory
        if (
            not _is_power_of_two(self._memory)
            or not _is_power_of_two(self._offset)
            or self._offset > _BOUNCE
        ):
            raise Error(
                t"{name} needs unsupported alignment: memory {self._memory},"
                t" offset {self._offset}"
            )

    def memory_alignment(self) -> Int:
        """Return the alignment in bytes that memory needs.

        This comes from the kernel. If it doesn't say, which needs Linux 6.1 and
        support in the filesystem, this is the page size, and at least 4096.
        """
        return self._memory

    def offset_alignment(self) -> Int:
        """Return the alignment that offsets and lengths need.

        It comes from the same source and is at least memory_alignment().
        """
        return self._offset

    def is_aligned(self, request: FileRange, dst: Span[UInt8, _]) -> Bool:
        """Return whether reading this range into dst avoids a copy.

        Args:
            request: The range to read.
            dst: The memory for that range alone. In a batch, this is the
                range's own part of the destination.
        """
        return self._is_aligned(request, Int(dst.unsafe_ptr()))

    def _is_aligned(self, request: FileRange, address: Int) -> Bool:
        return (request.offset | request.length) & (
            self._offset - 1
        ) == 0 and address & (self._memory - 1) == 0

    def _borrow(self) -> Fd[origin_of(self._fd)]:
        return self._fd.fd()


trait IoBuffer(Deinitable, Movable):
    """Owned memory that a queue can hold while the kernel uses it.

    Moving a value must not move the bytes that span returns, and nothing else
    may access them while the queue holds it. The compiler can't check either.
    Memory on the heap or from mmap qualifies. An inline array doesn't.
    """

    def span[o: Origin, //](ref[o] self) -> Span[UInt8, o]:
        """Borrow the memory."""
        ...


struct AlignedBuffer(IoBuffer, Sized):
    """Owned, reusable memory with a chosen alignment."""

    var _storage: List[UInt8]
    var _start: Int
    var _length: Int

    def __init__(
        out self, length: Int, *, alignment: Int = _FALLBACK_ALIGNMENT
    ) raises:
        """Allocate zeroed memory.

        Args:
            length: The number of bytes.
            alignment: A power of two, such as DirectFile.memory_alignment().
        """
        if length < 0:
            raise Error(t"negative length {length}")
        if not _is_power_of_two(alignment):
            raise Error(t"alignment {alignment} is not a power of two")
        if length > Int.max - alignment:
            raise Error("length overflows Int")
        # Writing every byte also matters for speed. btrfs reads through the
        # page cache into pages that were never touched.
        self._storage = List[UInt8](length=length + alignment - 1, fill=0)
        self._start = -Int(self._storage.unsafe_ptr()) & (alignment - 1)
        self._length = length

    def __len__(self) -> Int:
        """Return the number of bytes."""
        return self._length

    def span[o: Origin, //](ref[o] self) -> Span[UInt8, o]:
        """Borrow the memory."""
        # SAFETY: the storage holds _length bytes from _start and never
        # reallocates. The span borrows self, which owns it.
        var first = self._storage.unsafe_ptr().unsafe_offset(self._start)
        return Span(
            unsafe_ptr=first.unsafe_mut_cast[o.mut]().unsafe_origin_cast[o](),
            length=self._length,
        )
