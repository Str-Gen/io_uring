from io_uring import AlignedBuffer


def main() raises:
    var buffer = AlignedBuffer(4096)
    var span = buffer.span()
    var moved = buffer^
    span[0] = 1
    print(len(moved))
