"""Compare writes with a pwrite64 loop: bench/write.mojo DIR.

Writes to files in DIR and removes them afterwards.

- "batch" writes scattered ranges of a file that already has its full size, with
  PositionedWriter and with a loop, buffered and direct. "synced" includes a
  final sync.
- "extend" does the same to an empty file, in order.
- "peak" compares WriteQueue with a loop over a bare ring, which does nothing
  but submit and count.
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
    PositionedWriter,
    SharedFile,
    Write,
    WriteQueue,
)

comptime FILE = 1 << 28
comptime ROUNDS = 5
comptime BLOCK = 4096
comptime WRITES = 1 << 16


def fill(data: MutSpan[UInt8, _], seed: Int):
    """Write bytes that no compressor shrinks."""
    var words = data.unsafe_ptr().unsafe_bitcast[UInt64]()
    for i in range(len(data) // 8):
        var z = UInt64(i + seed * FILE) * 0x9E3779B97F4A7C15
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) * 0x94D049BB133111EB
        words.unsafe_offset(i).unsafe_write(z ^ (z >> 31))


def create(path: String, src: Span[UInt8, _]) raises:
    var file = open(path, "w")
    file.write_bytes(src)
    _ = external_call["fsync", Int32](Fd.borrow(file).unsafe_fd())
    file^.close()


def median(var times: List[Float64]) -> Float64:
    sort(times)
    return times[len(times) // 2]


def scattered(size: Int, count: Int, round: Int) -> List[FileRange]:
    var slots = FILE // size
    var ranges = List[FileRange]()
    for i in range(count):
        # An odd stride visits each slot once.
        var slot = (i * 7919 + round * 104729) % slots
        ranges.append(FileRange(slot * size, size))
    return ranges^


def in_order(size: Int, count: Int, round: Int) -> List[FileRange]:
    var ranges = List[FileRange]()
    for i in range(count):
        ranges.append(FileRange(i * size, size))
    return ranges^


def batch(path: String, src: Span[UInt8, _], size: Int, extend: Bool) raises:
    var count = min(FILE // size, 16384)
    var total = count * size
    for direct in [False, True]:
        for synced in [False, True]:
            var rates = List[Int]()
            for method in range(3):
                var writer = (
                    PositionedWriter(depth=256) if method
                    == 2 else PositionedWriter()
                )
                if method == 0:
                    writer = PositionedWriter.synchronous()
                var times = List[Float64]()
                for round in range(ROUNDS):
                    if extend:
                        open(path, "w").close()
                    var plain = open(path, "rw")
                    var file = DirectFile(path, writable=True)
                    writer.sync(file)
                    var ranges = in_order(
                        size, count, round
                    ) if extend else scattered(size, count, round)
                    var start = perf_counter()
                    if direct:
                        writer.write_many_from_at(file, ranges, src[:total])
                    else:
                        writer.write_many_from_at(plain, ranges, src[:total])
                    if synced:
                        writer.sync(file, data_only=True)
                    times.append(perf_counter() - start)
                    plain^.close()
                rates.append(Int(Float64(total) / (1 << 20) / median(times^)))
            var kind = "extend" if extend else "batch"
            var mode = "direct" if direct else "buffered"
            var end = ", synced" if synced else ""
            print(
                t"{kind} {size // 1024} KiB, {mode}{end}: loop"
                t" {rates[0]} MiB/s, PositionedWriter {rates[1]}, depth 256"
                t" {rates[2]}"
            )


def offset(i: Int) -> Int:
    return (i * 104729) % (FILE // BLOCK) * BLOCK


def bare(file: DirectFile, depth: Int) raises -> Float64:
    var ring = IoUring(sq_entries=UInt32(depth))
    var buffer = AlignedBuffer(depth * BLOCK)
    fill(buffer.span(), 1)
    var free = List[Int]()
    for i in range(depth):
        free.append(i)
    var next = 0
    var got = 0
    var start = perf_counter()
    while got < WRITES:
        var sq = ring.sq()
        while len(free) and next < WRITES:
            var i = free.pop()
            _ = (
                Write(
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
                raise Error("short write")
            free.append(Int(cqe.user_data))
            got += 1
    return perf_counter() - start


def queued(file: SharedFile, depth: Int) raises -> Float64:
    var queue = WriteQueue(depth=depth)
    var next = 0
    var start = perf_counter()
    while next < 2 * depth:
        var buffer = AlignedBuffer(BLOCK)
        fill(buffer.span(), next)
        _ = queue.write(file, FileRange(offset(next), BLOCK), buffer^)
        next += 1
    while True:
        guard case .some(var done) = queue.wait() else:
            return perf_counter() - start
        var buffer = done^.take()
        if next < WRITES:
            _ = queue.write(file, FileRange(offset(next), BLOCK), buffer^)
            next += 1


def peak(path: String) raises:
    var direct = DirectFile(path, writable=True)
    var shared = SharedFile(DirectFile(path, writable=True))
    for depth in [1, 32, 256]:
        var plain = List[Float64]()
        var queue = List[Float64]()
        for _ in range(ROUNDS):
            plain.append(bare(direct, depth))
            queue.append(queued(shared, depth))
        print(
            t"peak, direct 4 KiB, depth {depth}: bare ring"
            t" {Int(WRITES / median(plain^) / 1000)}k writes/s, WriteQueue"
            t" {Int(WRITES / median(queue^) / 1000)}k"
        )


def main() raises:
    var args = argv()
    guard len(args) == 2 else:
        raise Error("usage: write.mojo DIR")
    var directory = mkdtemp(dir=String(args[1]))
    var path = directory + "/data"
    var src = AlignedBuffer(FILE)
    fill(src.span(), 0)
    try:
        create(path, src.span())
        peak(path)
        for size in [BLOCK, 65536, 1 << 20, FILE]:
            batch(path, src.span(), size, False)
        for size in [65536, 1 << 20]:
            batch(path, src.span(), size, True)
    finally:
        remove(path)
        rmdir(directory)
