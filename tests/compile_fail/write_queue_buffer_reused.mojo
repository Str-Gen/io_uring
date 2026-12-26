from io_uring import AlignedBuffer, FileRange, SharedFile, WriteQueue


def main() raises:
    var queue = WriteQueue()
    var file = SharedFile(open("README.md", "r"))
    var buffer = AlignedBuffer(8)
    _ = queue.write(file, FileRange(0, 8), buffer^)
    buffer.span()[0] = 1
