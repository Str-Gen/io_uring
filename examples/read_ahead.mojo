"""Count a file's lines while the next part of it is being read."""

from std.os import stat
from std.sys import argv

from io_uring import AlignedBuffer, FileRange, ReadQueue, SharedFile

comptime WINDOW = 4 * 1024 * 1024


def main() raises:
    var args = argv()
    guard len(args) == 2 else:
        raise Error("usage: read_ahead.mojo FILE")
    var path = String(args[1])
    var size = stat(path).st_size
    var file = SharedFile(open(path, "r"))
    var queue = ReadQueue()

    # Two buffers: one being filled while the other is searched.
    var next = 0
    for _ in range(2):
        var range = FileRange(next, min(WINDOW, size - next))
        _ = queue.read(file, range, AlignedBuffer(WINDOW))
        next += range.length
    queue.submit()

    var lines = 0
    while True:
        guard case .some(var done) = queue.wait() else:
            break
        var length = done.range.length
        var buffer = done^.take()
        for value in buffer.span()[:length]:
            lines += Int(value == 10)
        if next < size:
            var range = FileRange(next, min(WINDOW, size - next))
            _ = queue.read(file, range, buffer^)
            next += range.length
            queue.submit()
    print(lines, "lines")
