# ReadQueue: event loops and measurements

## Waiting in an event loop

`ReadQueue` has no `async` code, but an awaitable needs only its public calls:

1. **Submit.** `read` returns an ID. Store the waiting task under that ID, then
   call `submit`.
2. **Suspend.** Register `poll_fd()` for reading with epoll or another loop, once
   per queue.
3. **Resume.** When the descriptor is readable, call `poll` until it returns
   `None`. Move each result to the task stored under `done.id` and wake it.

After `poll` returns `None` with requests pending, at least one read is running,
so the descriptor becomes readable again. Stopping earlier can lose a wakeup,
because the queue may hold a finished request that the descriptor doesn't show.

Dropping a waiting task must leave its request in the queue. The kernel still
writes to the buffer, so the loop drops the result when it arrives.

## Measurements

Medians of five rounds of [bench/read_queue.mojo](../bench/read_queue.mojo), Mojo
1.3.0. The 970 EVO holds encrypted btrfs and ran Linux 7.3. The 9100 PRO holds
ext4 and ran Linux 6.18.

**Random direct 4 KiB reads**, in thousands per second. The bare ring only submits
and counts, so it's the most that this approach allows. The 9100 PRO's machine has
fast and slow cores, so its numbers come from a thread pinned to a fast one:

| Depth | 970 EVO: bare ring | `ReadQueue` | 9100 PRO: bare ring | `ReadQueue` | `PositionedReader` |
| --- | --- | --- | --- | --- | --- |
| 1 | 11 | 11 | 24 | 24 | 24 |
| 32 | 192 | 189 | 829 | 819 | 798 |
| 128 | 197 | 193 | 1818 | 1614 | 1781 |
| 256 | 194 | 192 | 1921 | 1778 | 1836 |
| 512 | 193 | 190 | 1852 | 1713 | 1853 |

The default depth of 32 is enough for the 970 EVO. The 9100 PRO needs 128 or more.
The queue's own work costs about 65 ns per read. The core matters as much as the
depth: on a slow one, a bare ring reached at most 737 thousand.

**Summing a 1 GiB file in 8 MiB windows**, in milliseconds. More passes mean more
computation per window:

| | 970 EVO: read, then compute | Overlapped | 9100 PRO: read, then compute | Overlapped |
| --- | --- | --- | --- | --- |
| Cold, 1 pass | 337 | 298 | 226 | 160 |
| Cold, 4 passes | 523 | 318 | 400 | 249 |
| Cold, 16 passes | 1268 | 1037 | 1530 | 1290 |
| Cached, 1 pass | 105 | 64 | 173 | 120 |
| Cached, 4 passes | 289 | 246 | 403 | 348 |
| Cached, 16 passes | 1027 | 971 | 1358 | 1310 |

**Computing for 1 s without calling the queue**, with a cold 256 MiB request of
which 32 MiB fits. Without a call, the wait afterwards was 95 ms on the 970 EVO and
41 ms on the 9100 PRO, about the time to read the rest. With ten calls spread over
that second it was 14 ms and 0 ms. The 970 EVO's times include freeing the buffer.

## Why PositionedReader is separate

The two share how ranges are split, aligned, continued after a short read, and
taken back when the kernel refuses them. `PositionedReader` keeps its own loop:
it borrows your memory, which is safe only because it blocks, and it stops at the
first failure in request order. `ReadQueue` owns its memory and treats requests
independently.
