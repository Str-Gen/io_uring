"""Byte ranges of a file."""


@fieldwise_init
struct FileRange(TrivialRegisterPassable):
    """A byte offset from the start of a file and a byte count."""

    var offset: Int
    var length: Int

    def _error(self, reason: String, *, writes: Bool = False) -> Error:
        var verb = "write" if writes else "read"
        return Error(
            t"{verb} at offset {self.offset}, length {self.length}: {reason}"
        )

    @staticmethod
    def total_bytes(requests: Span[FileRange, _]) raises -> Int:
        """Validate every file range and return their checked length sum."""
        return FileRange._total_bytes[False](requests)

    @staticmethod
    def _total_bytes[writes: Bool](requests: Span[FileRange, _]) raises -> Int:
        var total = 0
        for request in requests:
            if request.offset < 0 or request.length < 0:
                raise request._error("negative offset or length", writes=writes)
            if request.length > Int.max - request.offset:
                raise request._error("end offset overflows Int", writes=writes)
            if request.length > Int.max - total:
                raise request._error(
                    "total batch length overflows Int", writes=writes
                )
            total += request.length
        return total
