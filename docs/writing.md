# Writing: measurements

Medians of five rounds of [bench/write.mojo](../bench/write.mojo), Mojo 1.3.0, in
MiB/s. "Overwrite" writes ranges at scattered offsets of a file that already has its
full size, and "Extend" grows an empty file in order. "Synced" includes one final
`fdatasync`. "Loop" is `PositionedWriter.synchronous()`, which calls `pwrite64`.

- **9100 PRO:** ext4, Linux 6.18, pinned to a fast core. The kernel's workers were
  pinned with it, which holds back buffered writes through a ring.
- **970 EVO:** encrypted btrfs, 96% full, Linux 7.3. Results varied a lot between
  rows, so read them as orders of magnitude.

| | Range | Mode | 9100 PRO: loop | Ring, depth 32 | Depth 256 | 970 EVO: loop | Ring, depth 32 | Depth 256 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Overwrite | 4 KiB | buffered | 3591 | 2556 | 2656 | 166 | 102 | 55 |
| Overwrite | 4 KiB | buffered, synced | 2550 | 1716 | 1772 | 30 | 31 | 28 |
| Overwrite | 4 KiB | direct | 349 | 3166 | 8010 | 23 | 28 | 37 |
| Overwrite | 4 KiB | direct, synced | 330 | 2799 | 7320 | 21 | 26 | 31 |
| Overwrite | 64 KiB | buffered | 6459 | 5557 | 5432 | 679 | 597 | 1108 |
| Overwrite | 64 KiB | buffered, synced | 2805 | 3386 | 3640 | 193 | 174 | 207 |
| Overwrite | 64 KiB | direct | 3541 | 12989 | 12990 | 204 | 187 | 187 |
| Overwrite | 64 KiB | direct, synced | 3511 | 12470 | 12450 | 176 | 187 | 366 |
| Overwrite | 1 MiB | buffered | 3092 | 2546 | 2579 | 856 | 787 | 1441 |
| Overwrite | 1 MiB | buffered, synced | 1858 | 1826 | 2085 | 275 | 516 | 467 |
| Overwrite | 1 MiB | direct | 9516 | 12980 | 12970 | 658 | 320 | 743 |
| Overwrite | 1 MiB | direct, synced | 8195 | 12443 | 12444 | 519 | 290 | 470 |
| Overwrite | 256 MiB | buffered | 2694 | 2546 | 2482 | 1472 | 1896 | 1469 |
| Overwrite | 256 MiB | buffered, synced | 2054 | 1908 | 1813 | 341 | 283 | 393 |
| Overwrite | 256 MiB | direct | 9414 | 13008 | 12969 | 319 | 496 | 293 |
| Overwrite | 256 MiB | direct, synced | 9251 | 12356 | 12464 | 425 | 323 | 238 |
| Extend | 64 KiB | buffered | 5934 | 5236 | 5264 | 1358 | 1341 | 1375 |
| Extend | 64 KiB | buffered, synced | 3832 | 3487 | 3513 | 215 | 428 | 364 |
| Extend | 64 KiB | direct | 2817 | 2661 | 2832 | 264 | 263 | 392 |
| Extend | 64 KiB | direct, synced | 2883 | 2619 | 2648 | 238 | 304 | 309 |
| Extend | 1 MiB | buffered | 5779 | 5739 | 5720 | 1234 | 1172 | 1206 |
| Extend | 1 MiB | buffered, synced | 3678 | 3670 | 3636 | 358 | 266 | 307 |
| Extend | 1 MiB | direct | 8664 | 8286 | 8425 | 407 | 371 | 398 |
| Extend | 1 MiB | direct, synced | 7913 | 7496 | 7453 | 412 | 323 | 342 |

Without pinning, buffered 1 MiB overwrites on the 9100 PRO reached 8618 MiB/s
through a ring, against 2893 for the loop.

## Peak

Random direct 4 KiB overwrites, in thousands per second:

| Depth | 9100 PRO: bare ring | `WriteQueue` | 970 EVO: bare ring | `WriteQueue` |
| --- | --- | --- | --- | --- |
| 1 | 73 | 72 | 6 | 6 |
| 32 | 799 | 779 | 7 | 7 |
| 256 | 2050 | 1778 | 7 | 13 |

## Which to use

- **Many ranges of a file with its full size:** a `DirectFile`, and depth 256 for
  small ranges. If you know the final size, allocate the file first.
- **A file that grows:** a ring gains nothing. Direct writes help for large ranges
  on a fast drive.
- **Small buffered writes:** measure. On btrfs the kernel handed each to a worker,
  and the workers waited for one another.
