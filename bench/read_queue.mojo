"""Measure background reads: bench/read_queue.mojo DIR.

Writes a 1 GiB file of incompressible data to DIR and removes it afterwards.

- "overlap" sums a file window by window, reading each before computing on it or
  while computing on the one before.
- "peak" compares random direct 4 KiB reads with a loop over a bare ring, which
  does nothing but submit and count.
- "neglect" computes without calling the queue, to show what the pieces that
  didn't fit cost.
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
    IoUring,
    PositionedReader,
    Read,
    ReadQueue,
    SharedFile,
)

comptime FILE = 1 << 30
comptime WINDOW = 8 << 20
comptime ROUNDS = 5
comptime BLOCK = 4096
comptime READS = 1 << 17


def word(i: Int) -> UInt64:
    """Return the file's i-th group of 8 bytes, which no compressor shrinks."""
    var z = UInt64(i) * 0x9E3779B97F4A7C15 + 0x9E3779B97F4A7C15
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
    z = (z ^ (z >> 27)) * 0x94D049BB133111EB
    return z ^ (z >> 31)


def create(path: String) raises -> UInt64:
    """Write the file and return the checksum that consume computes."""
    var block = List[UInt64](length=(1 << 20) // 8, fill=0)
    var file = open(path, "w")
    var sum = UInt64(0)
    for start in range(0, FILE // 8, len(block)):
        for i in range(len(block)):
            block[i] = word(start + i)
        var bytes = Span(
            unsafe_ptr=block.unsafe_ptr().unsafe_bitcast[UInt8](),
            length=len(block) * 8,
        )
        file.write_bytes(bytes)
        sum += consume(bytes, 1)
    if external_call["fsync", Int32](Fd.borrow(file).unsafe_fd()):
        raise Error("fsync failed")
    file^.close()
    return sum


def consume(data: Span[UInt8, _], passes: Int) -> UInt64:
    """Stand in for work on the data. More passes take longer."""
    var words = data.unsafe_ptr().unsafe_bitcast[UInt64]()
    var sum = UInt64(0)
    for run in range(passes):
        sum = 0
        for i in range(len(data) // 8):
            var value = words.unsafe_offset(i)[]
            sum += (value ^ (value >> 29)) * 0xBF58476D1CE4E5B9
        # Keep the compiler from merging the passes.
        if sum == UInt64(run):
            print(end="")
    return sum


def drop_cache(path: String) raises:
    comptime POSIX_FADV_DONTNEED = Int32(4)
    var file = open(path, "r")
    if external_call["posix_fadvise", Int32](
        Fd.borrow(file).unsafe_fd(), Int64(0), Int64(0), POSIX_FADV_DONTNEED
    ):
        raise Error("posix_fadvise failed")
    file^.close()


def blocking(path: String, passes: Int) raises -> UInt64:
    var file = open(path, "r")
    var reader = PositionedReader()
    var buffer = AlignedBuffer(WINDOW)
    var sum = UInt64(0)
    for start in range(0, FILE, WINDOW):
        reader.read_into_at(file, start, buffer.span())
        sum += consume(buffer.span(), passes)
    return sum


def overlapped(path: String, passes: Int) raises -> UInt64:
    """Keep two windows ahead of the computation."""
    var file = SharedFile(open(path, "r"))
    var queue = ReadQueue()
    var next = 0
    for _ in range(3):
        _ = queue.read(file, FileRange(next, WINDOW), AlignedBuffer(WINDOW))
        next += WINDOW
    queue.submit()
    var sum = UInt64(0)
    while True:
        guard case .some(var done) = queue.wait() else:
            return sum
        var buffer = done^.take()
        sum += consume(buffer.span(), passes)
        if next < FILE:
            _ = queue.read(file, FileRange(next, WINDOW), buffer^)
            next += WINDOW
            queue.submit()


def overlap(path: String, expected: UInt64) raises:
    for cold in [True, False]:
        for passes in [1, 4, 16]:
            var times = [List[Float64](), List[Float64]()]
            for _ in range(ROUNDS):
                for mode in range(2):
                    if cold:
                        drop_cache(path)
                    else:
                        _ = blocking(path, 1)
                    var start = perf_counter()
                    var sum = overlapped(path, passes) if mode else blocking(
                        path, passes
                    )
                    times[mode].append(perf_counter() - start)
                    if sum != expected:
                        raise Error("wrong data")
            for mode in range(2):
                sort(times[mode])
            var before = times[0][ROUNDS // 2]
            var after = times[1][ROUNDS // 2]
            var cache = "cold" if cold else "cached"
            print(
                t"overlap, {cache}, {passes} passes: read then compute"
                t" {Int(before * 1000)} ms, overlapped {Int(after * 1000)} ms"
            )


def offset(i: Int) -> Int:
    # An odd stride visits each block once, in a scattered order.
    return (i * 104729) % (FILE // BLOCK) * BLOCK


def bare(file: DirectFile, depth: Int) raises -> Float64:
    var ring = IoUring(sq_entries=UInt32(depth))
    var buffer = AlignedBuffer(depth * BLOCK)
    var free = List[Int]()
    for i in range(depth):
        free.append(i)
    var next = 0
    var got = 0
    var start = perf_counter()
    while got < READS:
        var sq = ring.sq()
        while len(free) and next < READS:
            var i = free.pop()
            _ = (
                Read(
                    sq.__next__(),
                    file._borrow(),
                    buffer.span()[i * BLOCK : (i + 1) * BLOCK],
                )
                .offset(UInt64(offset(next)))
                .user_data(UInt64(i))
            )
            next += 1
        _ = ring.submit_and_wait(wait_nr=1)
        for cqe in ring.cq(wait_nr=0):
            if Int(cqe.res) != BLOCK:
                raise Error("short read")
            free.append(Int(cqe.user_data))
            got += 1
    return perf_counter() - start


def queued(file: SharedFile, depth: Int) raises -> Float64:
    var queue = ReadQueue(depth=depth)
    var next = 0
    var start = perf_counter()
    while next < 2 * depth:
        var range = FileRange(offset(next), BLOCK)
        _ = queue.read(file, range, AlignedBuffer(BLOCK))
        next += 1
    while True:
        guard case .some(var done) = queue.wait() else:
            return perf_counter() - start
        var buffer = done^.take()
        if next < READS:
            _ = queue.read(file, FileRange(offset(next), BLOCK), buffer^)
            next += 1


def batched(file: DirectFile) raises -> Float64:
    var reader = PositionedReader()
    var ranges = List[FileRange]()
    for i in range(READS):
        ranges.append(FileRange(offset(i), BLOCK))
    var buffer = AlignedBuffer(READS * BLOCK)
    var start = perf_counter()
    reader.read_many_into_at(file, ranges, buffer.span())
    return perf_counter() - start


def median(var times: List[Float64]) -> Float64:
    sort(times)
    return times[len(times) // 2]


def peak(path: String) raises:
    var direct = DirectFile(path)
    var shared = SharedFile(DirectFile(path))
    var reader = List[Float64]()
    for _ in range(ROUNDS):
        reader.append(batched(direct))
    var rate = Int(READS / median(reader^) / 1000)
    print(t"peak, depth 32: PositionedReader {rate}k reads/s")
    for depth in [1, 32, 128, 256, 512]:
        var plain = List[Float64]()
        var queue = List[Float64]()
        for _ in range(ROUNDS):
            plain.append(bare(direct, depth))
            queue.append(queued(shared, depth))
        print(
            t"peak, depth {depth}: bare ring"
            t" {Int(READS / median(plain^) / 1000)}k reads/s, ReadQueue"
            t" {Int(READS / median(queue^) / 1000)}k"
        )


def neglect(path: String) raises:
    var file = SharedFile(open(path, "r"))
    # 256 pieces, of which 32 fit.
    for calls in [0, 1, 10, 100]:
        var left = List[Float64]()
        for _ in range(ROUNDS):
            drop_cache(path)
            var queue = ReadQueue()
            _ = queue.read(
                file, FileRange(0, FILE // 4), AlignedBuffer(FILE // 4)
            )
            queue.submit()
            var start = perf_counter()
            for i in range(calls + 1):
                while perf_counter() - start < Float64(i + 1) / Float64(
                    calls + 1
                ):
                    pass
                queue.submit()
            start = perf_counter()
            guard case .some(var done) = queue.wait() else:
                raise Error("nothing pending")
            left.append(perf_counter() - start)
            _ = done^.take()
        print(
            t"neglect, 256 MiB, {calls} calls during 1 s of work: then"
            t" waited {Int(median(left^) * 1000)} ms"
        )


def main() raises:
    var args = argv()
    guard len(args) == 2 else:
        raise Error("usage: read_queue.mojo DIR")
    var directory = mkdtemp(dir=String(args[1]))
    var path = directory + "/data"
    try:
        var sum = create(path)
        overlap(path, sum)
        peak(path)
        neglect(path)
    finally:
        remove(path)
        rmdir(directory)
