from io_uring import SharedFile


def main() raises:
    var file = open("README.md", "r")
    var shared = SharedFile(file^)
    file^.close()
    _ = shared
