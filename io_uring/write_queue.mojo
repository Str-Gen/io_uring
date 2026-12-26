"""Writes that run while the caller computes."""

from .direct import AlignedBuffer, IoBuffer
from .file_range import FileRange
from .qp import IoUring
from .queue import Finished, RequestId, SharedFile, _enter_queue, _Queue


struct WriteQueue[
    Buffer: IoBuffer = AlignedBuffer,
    *,
    _enter: def(IoUring[], UInt32, UInt32) thin -> Int64 = _enter_queue,
](Movable):
    """Runs writes in the background and hands each back when it finishes.

    write adds a request, submit starts what fits, and poll or wait returns
    finished requests in any order. Only wait and sync block. Requests are split into
    pieces, of which at most `depth` run at once. The rest start when you call
    submit, poll or wait. Nothing starts between calls.

    The queue owns each buffer from write until it returns the request. Dropping
    the queue discards what hasn't started and waits for what has. Mojo drops
    it after its last use, so wait for every request before that.

    Requests run in any order, even on the same file. If two that are pending
    overlap, either may win. A finished write may not be on disk yet. See sync.

    Use a queue from one thread at a time.

    Parameters:
        Buffer: The type of memory that requests use.
        _enter: Stands in for the system call in tests.
    """

    var _queue: _Queue[Self.Buffer, writes=True, enter=Self._enter]

    def __init__(
        out self, *, depth: Int = 32, allow_fallback: Bool = False
    ) raises:
        """Set up a ring.

        Args:
            depth: The most pieces to run at once. Fast drives need more than
                32 to reach their peak with small writes.
            allow_fallback: Use pwrite if ring setup fails. Writes then run only
                inside wait and sync, so they can't overlap with computation.
        """
        self._queue = {depth = depth, allow_fallback = allow_fallback}

    def fallback_reason(self) -> Optional[String]:
        """Return the setup error if this queue fell back to pwrite."""
        return self._queue.backend.fallback_reason.copy()

    def method(self) -> StaticString:
        """Return "uring" or "pwrite"."""
        return self._queue.backend.method(otherwise="pwrite")

    def pending(self) -> Int:
        """Return how many requests have not been handed back."""
        return self._queue.pending()

    def poll_fd(self) -> Optional[Int32]:
        """Return a descriptor for an event loop, or None without a ring.

        If poll returned None and requests are pending, the descriptor becomes
        readable once there is progress. Then call poll until it returns None.
        The queue owns the descriptor.
        """
        return self._queue.poll_fd()

    def write(
        mut self, file: SharedFile, range: FileRange, var buffer: Self.Buffer
    ) raises -> RequestId:
        """Add a request that writes the start of buffer to the whole range.

        This doesn't start it. Call submit once after adding a group.

        Raises:
            If the range is invalid or longer than the buffer, the file is in
            append mode, or a direct write isn't aligned. This drops the
            buffer.
        """
        return self._queue.add(file, range, buffer^)

    def submit(mut self):
        """Start as many added pieces as fit, without waiting.

        A write that the kernel refuses is returned as a failed request.
        """
        self._queue.submit()

    def poll(mut self) -> Optional[Finished[Self.Buffer]]:
        """Return a finished request, or None if there is none yet.

        This also submits. Without a ring it never writes, so call wait instead.
        """
        return self._queue.poll()

    def wait(mut self) raises -> Optional[Finished[Self.Buffer]]:
        """Return a finished request, waiting for one if necessary.

        This also submits. None means that no request is pending.

        Raises:
            If waiting itself fails. The requests then stay pending. A failed
            write doesn't raise here but is returned with its error.
        """
        return self._queue.wait()

    def sync(mut self, file: SharedFile, *, data_only: Bool = False) raises:
        """Run every request to its end, then flush the file to disk.

        The requests still have to be taken with poll or wait, which is also
        where a failed one reports its error. Check them all before you rely on
        the file.

        Args:
            file: The file to flush.
            data_only: Skip metadata that reading the data doesn't need, such
                as the modification time.

        Raises:
            If flushing fails. Don't retry: the kernel may have dropped the
            data, and a second call can then succeed without it.
        """
        self._queue.sync(file, data_only=data_only)
