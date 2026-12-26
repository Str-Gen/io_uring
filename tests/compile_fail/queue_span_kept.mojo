from io_uring import AlignedBuffer, FileRange, ReadQueue, SharedFile


def main() raises:
    var queue = ReadQueue()
    var file = SharedFile(open("README.md", "r"))
    var buffer = AlignedBuffer(8)
    var span = buffer.span()
    _ = queue.read(file, FileRange(0, 8), buffer^)
    span[0] = 1
