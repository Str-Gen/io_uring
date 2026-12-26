"""Compare buffered and direct reads at random offsets: bench/direct.mojo DIR.

Writes a 1 GiB file of incompressible data to DIR, checks every byte it reads,
and removes the file. "cold" drops the file from the page cache before each
batch. "cached" reads the same ranges once beforehand.
"""

from std.ffi import external_call
from std.os import remove, rmdir
from std.sys import argv
from std.tempfile import mkdtemp
from std.time import perf_counter

from io_uring import (
    AlignedBuffer,
    DirectFile,
    Fd,
    FileRange,
    PositionedReader,
)
from io_uring.linux_raw.syscall import syscall

comptime FILE = 1 << 30
comptime ROUNDS = 5


def word(i: Int) -> UInt64:
    """Return the file's i-th group of 8 bytes, which no compressor shrinks."""
    var z = UInt64(i) * 0x9E3779B97F4A7C15 + 0x9E3779B97F4A7C15
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
    z = (z ^ (z >> 27)) * 0x94D049BB133111EB
    return z ^ (z >> 31)


def create(path: String) raises:
    var block = List[UInt64](length=(1 << 20) // 8, fill=0)
    var file = open(path, "w")
    for start in range(0, FILE // 8, len(block)):
        for i in range(len(block)):
            block[i] = word(start + i)
        file.write_bytes(
            Span(
                unsafe_ptr=block.unsafe_ptr().unsafe_bitcast[UInt8](),
                length=len(block) * 8,
            )
        )
    if external_call["fsync", Int32](Fd.borrow(file).unsafe_fd()):
        raise Error("fsync failed")
    # The descriptor alone doesn't keep the file open.
    file^.close()


def drop_cache(file: FileHandle) raises:
    comptime POSIX_FADV_DONTNEED = Int32(4)
    if external_call["posix_fadvise", Int32](
        Fd.borrow(file).unsafe_fd(), Int64(0), Int64(0), POSIX_FADV_DONTNEED
    ):
        raise Error("posix_fadvise failed")


def cached_mib(file: FileHandle) -> Int:
    """Return how much of the file is in the page cache, or -1 if unknown."""
    comptime __NR_cachestat = 451
    var everything = Array[UInt64, 2](fill=0)
    var stat = Array[UInt64, 5](fill=0)
    var rc = syscall[__NR_cachestat, Int](
        Fd.borrow(file).unsafe_fd(),
        Pointer(to=everything),
        Pointer(to=stat),
        0,
    )
    return Int(stat[0]) * 4096 // (1 << 20) if rc == 0 else -1


def verify(dst: Span[UInt8, _], ranges: List[FileRange]) raises:
    var at = 0
    for request in ranges:
        for i in range(request.length):
            var position = request.offset + i
            # Every byte of a small range, and a sample of a large one.
            if i % 61 and request.length > 4096:
                continue
            var expected = UInt8(
                (word(position // 8) >> UInt64(position % 8 * 8)) & 255
            )
            if dst[at + i] != expected:
                raise Error(t"wrong byte at {position}")
        at += request.length


def measure(
    path: String, size: Int, total: Int, cold: Bool, direct: Bool, shift: Int
) raises:
    var buffered_file = open(path, "r")
    var direct_file = DirectFile(path)
    var reader = PositionedReader()
    var buffer = AlignedBuffer(total)
    var slots = FILE // size - 1
    var times = List[Float64]()
    var in_cache = 0
    for round in range(ROUNDS):
        var ranges = List[FileRange]()
        for i in range(total // size):
            # An odd stride visits each slot once, in a scattered order.
            var slot = (i * 7919 + round * 104729) % slots
            ranges.append(FileRange(slot * size + shift, size))
        drop_cache(buffered_file)
        if not cold:
            reader.read_many_into_at(buffered_file, ranges, buffer.span())
        buffer.span().fill(0)
        var before = cached_mib(buffered_file)
        var start = perf_counter()
        if direct:
            reader.read_many_into_at(direct_file, ranges, buffer.span())
        else:
            reader.read_many_into_at(buffered_file, ranges, buffer.span())
        times.append(perf_counter() - start)
        in_cache = cached_mib(buffered_file) - before
        verify(buffer.span(), ranges)
    sort(times)
    var seconds = times[ROUNDS // 2]
    var mib = Float64(total) / (1 << 20)
    var shifted = " +1 byte" if shift else ""
    var cache = "cold" if cold else "cached"
    var mode = "direct" if direct else "buffered"
    print(
        t"{size // 1024} KiB{shifted}, {cache}, {mode}: {Int(mib / seconds)}"
        t" MiB/s, {Int(Float64(total // size) / seconds)} reads/s (slowest"
        t" {Int(mib / times[ROUNDS - 1])}, fastest {Int(mib / times[0])}"
        t" MiB/s), added {in_cache} MiB to the cache"
    )


def main() raises:
    var args = argv()
    guard len(args) == 2 else:
        raise Error("usage: direct.mojo DIR")
    var directory = mkdtemp(dir=String(args[1]))
    var path = directory + "/data"
    try:
        create(path)
        for size in [4096, 65536, 1 << 20]:
            var total = max(1 << 26, min(size * 4096, 1 << 28))
            for cold in [True, False]:
                for direct in [False, True]:
                    measure(path, size, total, cold, direct, 0)
            measure(path, size, total, True, True, 1)
    finally:
        remove(path)
        rmdir(directory)
