"""Read a file given as an argument without the page cache."""

from std.sys import argv

from io_uring import AlignedBuffer, DirectFile, FileRange, PositionedReader


def main() raises:
    var args = argv()
    guard len(args) == 2 else:
        raise Error("usage: direct_read.mojo FILE")
    var size: Int
    with open(args[1], "r") as ordinary:
        size = Int(ordinary.seek(0, 2))

    # Raises if the filesystem refuses O_DIRECT.
    var file = DirectFile(args[1])
    var reader = PositionedReader()
    var buffer = AlignedBuffer(size, alignment=file.memory_alignment())

    # Any range works, including a file size that isn't a multiple of a block.
    reader.read_into_at(file, 0, buffer.span())
    print("read", size, "bytes directly with", reader.method())

    # Only aligned ranges avoid a copy.
    var block = file.offset_alignment()
    if size >= block:
        var first = FileRange(0, block)
        print("copied:", not file.is_aligned(first, buffer.span()[:block]))
