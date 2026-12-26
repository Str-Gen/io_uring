"""Copy a file to a temporary one, reading and writing in the background."""

from std.os import remove, rmdir, stat
from std.sys import argv
from std.tempfile import mkdtemp

from io_uring import (
    AlignedBuffer,
    FileRange,
    ReadQueue,
    SharedFile,
    WriteQueue,
)

comptime PART = 1024 * 1024


def copy(source: String, target: String) raises:
    var size = stat(source).st_size
    var input = SharedFile(open(source, "r"))
    var output = SharedFile(open(target, "w"))
    var reads = ReadQueue()
    var writes = WriteQueue()

    # Each of the buffers goes from reading to writing and back.
    var next = 0
    for _ in range(8):
        var range = FileRange(next, min(PART, size - next))
        _ = reads.read(input, range, AlignedBuffer(PART))
        next += range.length
    reads.submit()

    while reads.pending() or writes.pending():
        if reads.pending():
            guard case .some(var done) = reads.wait() else:
                break
            var range = done.range
            _ = writes.write(output, range, done^.take())
            writes.submit()
        while True:
            var finished = writes.poll() if reads.pending() else writes.wait()
            guard case .some(var done) = finished^ else:
                break
            var buffer = done^.take()
            if next < size:
                var range = FileRange(next, min(PART, size - next))
                _ = reads.read(input, range, buffer^)
                next += range.length
                reads.submit()
                break
    writes.sync(output)


def main() raises:
    var args = argv()
    guard len(args) == 2 else:
        raise Error("usage: write_copy.mojo FILE")
    var source = String(args[1])
    var directory = mkdtemp()
    var target = directory + "/copy"
    try:
        copy(source, target)
        var same = (
            open(source, "r").read_bytes() == open(target, "r").read_bytes()
        )
        print("copied", stat(target).st_size, "bytes, identical:", same)
    finally:
        remove(target)
        rmdir(directory)
