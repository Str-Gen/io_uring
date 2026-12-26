# io_uring

Linux [`io_uring`](https://man7.org/linux/man-pages/man7/io_uring.7.html) for
Mojo. Start with the entry point that fits:

- **`PositionedReader`** reads exact byte ranges from a file, many at a time.
  Start here if you want bytes from a file.
- **`ReadQueue`** reads ranges in the background while your program computes,
  from any number of files. Use it to build a loader or a read-ahead.
- **`PositionedWriter`** and **`WriteQueue`** are their counterparts for writing.
- **`IoUring`** is a thin, typed layer over the kernel's submission and
  completion queues. Use it for sockets, or control over batching.

This is a fork of [dmitry-salin/io_uring](https://github.com/dmitry-salin/io_uring).

## Requirements

- Linux on x86-64 or aarch64, kernel 5.6 or later for reads
- Mojo 1.3.0
- A host that permits io_uring. Many container sandboxes block it.

Some features need a newer kernel. See [kernel versions](#kernel-versions).

## Install

Install [Pixi](https://pixi.sh), then build the package from a checkout:

```sh
git clone --branch v0.3.0 https://github.com/Str-Gen/io_uring.git
cd io_uring
pixi run build
```

This writes `io_uring.mojoc` to `build/`. Pass that directory to Mojo:

```sh
mojo run -I path/to/io_uring/build your_program.mojo
```

## Read ranges from a file

```mojo
from io_uring import FileRange, PositionedReader


def main() raises:
    var file = open("README.md", "r")
    var reader = PositionedReader()

    # One range, returned as a List[UInt8].
    var start = reader.read_exact_at(file, 0, 8)

    # Several ranges in one batch, returned in request order.
    ref [a, b] = reader.read_many_exact_at(
        file, [FileRange(0, 4), FileRange(16, 32)]
    )
    print(len(start), len(a), len(b))
```

[examples/read_ranges.mojo](examples/read_ranges.mojo) is a longer version you
can run on any file:

```sh
pixi run mojo run -I . examples/read_ranges.mojo README.md
```

There are four read methods. Choose by the number of ranges and by who owns the
memory:

| | New memory | Your memory |
| --- | --- | --- |
| **One range** | `read_exact_at(file, offset, length)` | `read_into_at(file, offset, span)` |
| **Many ranges** | `read_many_exact_at(file, ranges)` | `read_many_into_at(file, ranges, span)` |

Offsets and lengths are both `Int`. All four:

- read every requested byte or raise. Reaching the end of the file early is an
  error, and the message gives the offset, length and reason.
- check every range before reading anything.
- leave the file cursor where it was.
- wait for every read they started before returning or raising, so you can reuse
  the reader and your memory straight away.

Create one reader and keep it, since setting up a ring costs more than a small
read. Use it from one thread at a time.

### Read into your own memory

`read_many_into_at` packs the ranges one after another in request order. The
span must be exactly the total length, which `FileRange.total_bytes` computes.
Slice a larger buffer to fit.

```mojo
var ranges: Array[FileRange, 2] = [FileRange(4, 3), FileRange(0, 4)]
var n = FileRange.total_bytes(Span(ranges))
var arena = List[UInt8](length=1024, fill=0)
reader.read_many_into_at(file, Span(ranges), Span(arena)[:n])
```

If a read fails, the span may be partly filled, so discard its contents. If an
accelerator shares the memory, finish its work on the span before refilling it.

### When io_uring isn't available

| Constructor | Without io_uring |
| --- | --- |
| `PositionedReader()` | Raises |
| `PositionedReader(allow_fallback=True)` | Uses `pread64` and records why |
| `PositionedReader.synchronous()` | Always uses `pread64` |

`reader.method()` returns `"uring"` or `"pread"`. After a fallback,
`reader.fallback_reason()` holds the setup error. The choice is made once, when
the reader is created. A read that fails later always raises.

### How reads are split

The reader splits ranges into pieces of at most 1 MiB, or 512 KiB for a
`DirectFile`, and keeps up to 32 in flight, taking the next pieces as others
finish. `PositionedReader(depth=128)` keeps more, which fast drives need to reach
their peak with small direct reads. One large range is therefore read in parallel, and there's no need to
split it yourself. `pread64` reads one piece at a time.

### Bypass the page cache

`DirectFile` opens a file with `O_DIRECT`, so reads go from the drive to your
memory without passing through the page cache:

```mojo
from io_uring import AlignedBuffer, DirectFile, PositionedReader

var file = DirectFile("data.bin")
var reader = PositionedReader()
var buffer = AlignedBuffer(1024 * 1024, alignment=file.memory_alignment())
reader.read_into_at(file, 0, buffer.span())
```

Use it for data you read once, or cache yourself, and for files much larger than
memory. For files you read repeatedly, the page cache is usually faster. Measure
on your own drive, since the gain ranges from none to almost 4x:

| Cold random reads, MiB/s | 4 KiB | 64 KiB | 1 MiB |
| --- | --- | --- | --- |
| NVMe 970 EVO, encrypted btrfs: buffered | 597 | 2036 | 1761 |
| direct | 742 | 1911 | 3349 |
| SATA 870 EVO, encrypted btrfs: buffered | 253 | 493 | 536 |
| direct | 253 | 497 | 539 |
| NVMe 9100 PRO, ext4: buffered | 984 | 2358 | 3364 |
| direct | 1757 | 8543 | 8919 |

These are medians of five batches from [bench/direct.mojo](bench/direct.mojo).
Buffered reads of cached data reached 5200 to 8800 MiB/s, which only the ext4
drive could beat, from 64 KiB up.

`read_into_at` and `read_many_into_at` accept a `DirectFile`, and still read
every byte or raise. Direct I/O needs aligned offsets, lengths and memory:

- **Aligned ranges** are read straight into your memory. `file.is_aligned(range,
  span)` tells you whether a range is. `AlignedBuffer` provides the memory.
- **Other ranges** work too. The reader reads the aligned blocks around them and
  copies the bytes you asked for. It keeps memory for this, allocated when first
  needed: 128 KiB times the depth, so 4 MiB by default.
- **The alignment** comes from the kernel (`file.offset_alignment()` and
  `file.memory_alignment()`). If the kernel or filesystem doesn't report it, as
  on btrfs, it's the page size, and at least 4096.

`DirectFile` raises if the file doesn't support `O_DIRECT`, and never opens it
normally instead. The filesystem can still use the page cache for some reads.
btrfs does so for compressed files, and for reads into memory that was never
written to. `AlignedBuffer` writes its memory once to avoid the latter.

[examples/direct_read.mojo](examples/direct_read.mojo) is a complete program.

## Read while you compute

`ReadQueue` starts reads and returns. You take each range when it arrives:

```mojo
from io_uring import AlignedBuffer, FileRange, ReadQueue, SharedFile

var file = SharedFile(open("data.bin", "r"))
var queue = ReadQueue()
for i in range(4):
    _ = queue.read(file, FileRange(i * 4096, 4096), AlignedBuffer(4096))
queue.submit()

compute()

while True:
    guard case .some(var done) = queue.wait() else:
        break
    print("range at", done.range.offset)
    var buffer = done^.take()
    use(buffer.span())
```

| Call | What it does | Can wait |
| --- | --- | --- |
| `read(file, range, buffer^)` | Adds a request and returns its ID | No |
| `submit()` | Starts what fits | No |
| `poll()` | Submits, then returns a finished request or `None` | No |
| `wait()` | Returns a finished request, or `None` if none is pending | Yes |

- **Requests finish in any order.** `done.id` equals the ID that `read`
  returned, and `done.range` is the range.
- **A failed request doesn't affect the others.** `done.error` holds the reason,
  and `done^.take()` raises it. `done^.into_buffer()` returns the buffer either
  way.
- **The queue owns the buffer until the request is done**, so the compiler
  rejects touching it too early. Pass it to `read` again to reuse it. It may be
  longer than the range.
- **Nothing starts between calls.** A queue runs `depth` pieces at once, 32 by
  default, each up to 1 MiB or 512 KiB with `DirectFile`. If you add more than
  that, call `submit` now and then during long computations.
- **Keep the queue while you want its reads.** Mojo drops it after its last use.
  It then waits for the reads that are running and discards the rest.
- **Submitting costs time too.** The kernel does part of the work inside that
  call. The queue hands ordinary reads from 16 KiB up to a kernel worker to keep
  it short.

`SharedFile` takes an ordinary file or a `DirectFile`. Copies share the open
file, which stays open until the last request on it finishes.

To read into other memory, such as pages registered with an accelerator, write a
type that implements `IoBuffer` and use `ReadQueue[YourBuffer]`. Moving a value
of that type must not move its bytes. The compiler can't check this.

`ReadQueue(allow_fallback=True)` uses `pread64` where io_uring isn't available.
Reads then run only inside `wait`, so they don't overlap with your computation,
and `poll` never finishes one that has bytes to read.

An event loop can watch `queue.poll_fd()`. See
[docs/read-queue.md](docs/read-queue.md), which also has measurements.
[examples/read_ahead.mojo](examples/read_ahead.mojo) is a complete program.

## Write ranges to a file

`PositionedWriter` writes every byte at the offsets you give, or raises. It
leaves the file cursor alone:

```mojo
from io_uring import FileRange, PositionedWriter

var file = open("out.bin", "w")
var writer = PositionedWriter()
writer.write_from_at(file, 0, header)

# Consecutive parts of one span go to different places.
var ranges: Array[FileRange, 2] = [FileRange(4096, 100), FileRange(8192, 50)]
writer.write_many_from_at(file, Span(ranges), data)

writer.sync(file)
```

`WriteQueue` writes in the background. It works like `ReadQueue`, with
`write(file, range, buffer^)` in place of `read`:

```mojo
from io_uring import AlignedBuffer, FileRange, SharedFile, WriteQueue

var file = SharedFile(open("out.bin", "w"))
var queue = WriteQueue()
_ = queue.write(file, FileRange(0, 4096), AlignedBuffer(4096))
queue.submit()
compute()
queue.sync(file)
while True:
    guard case .some(var done) = queue.wait() else:
        break
    _ = done^.take()  # raises if this write failed
```

Things to know:

- **A finished write isn't on disk yet.** Call `sync`, or `sync(file,
  data_only=True)` to skip metadata such as the modification time.
  `WriteQueue.sync` first runs every request, and waits for them. Failed writes are
  still reported by `take`, so check each one.
- **Don't retry a failed `sync`.** The kernel may have dropped the data, and a
  second call can then succeed without it. Write the data again.
- **A new file's name needs its own sync**, of the directory that holds it.
- **After an error, assume nothing about the ranges** of the call that failed. Any
  part of any of them may have been written.
- **Don't overlap ranges** in one call, or in requests that are pending together.
  They're written in any order. The library doesn't check this.
- **Append mode is rejected**, because Linux then ignores the offset.
- **Dropping a `WriteQueue` discards writes that haven't started.** Take every
  request first.

### When this is faster

The gain is in direct writes to a file that already has its full size. At scattered
offsets on an NVMe 9100 PRO with ext4, in MiB/s:

| Direct writes | `pwrite64` loop | `PositionedWriter` | with `depth=256` |
| --- | --- | --- | --- |
| 4 KiB | 349 | 3166 | 8010 |
| 64 KiB | 3541 | 12989 | 12990 |
| 1 MiB | 9516 | 12980 | 12970 |

Use `DirectFile(path, writable=True)` for the direct ones. Its ranges and memory
must be aligned, as `file.is_aligned` reports, because padding a write would
overwrite the bytes next to it. To end a file at another length, write the padded
last block and shorten the file.

Elsewhere it often doesn't help. Growing a file from empty wasn't faster. Buffered
writes were faster in some runs and slower in others. On an encrypted btrfs drive
that was almost full, no method was reliably faster, and small buffered writes were
slower than the loop (102 against 166 MiB/s). `PositionedWriter.synchronous()`
gives you the loop. See
[docs/writing.md](docs/writing.md) for every measurement.

[examples/write_copy.mojo](examples/write_copy.mojo) copies a file with both
queues.

## Use a ring directly

Take a submission entry, describe an operation, submit it, then read the
completion. This is the core of
[examples/ring_read.mojo](examples/ring_read.mojo):

```mojo
from io_uring import Fd, IoUring, Read

var file = open("README.md", "r")
var buffer = List[UInt8](length=64, fill=0)
var ring = IoUring(sq_entries=8)

var sq = ring.sq()
guard sq else:
    raise Error("submission queue is full")
_ = (
    Read(sq.__next__(), Fd.borrow(file), Span(buffer))
    .offset(0)
    .user_data(42)
)

_ = ring.submit_and_wait(wait_nr=1)

for cqe in ring.cq(wait_nr=0):
    guard cqe.res >= 0 else:
        raise Error(t"errno {-cqe.res}")
    print("request", cqe.user_data, "read", cqe.res, "bytes")

# The kernel uses both until the completion arrives.
_ = buffer^
file^.close()
```

Things to know:

- **Failed operations don't raise.** They complete with a negative errno in
  `cqe.res`. `submit_and_wait` and `cq` raise if the system call itself fails.
  The error is an `Errno`, so you can write
  `except e: if e is Errno.ETIME: ...` with `Errno` from
  `io_uring.mojix.errno`.
- **Completions arrive in any order.** Set `user_data` to tell them apart.
- **Transfers can be short.** `cqe.res` is the byte count, which may be less
  than you asked for. One operation moves at most 4 GiB, so a longer span is
  always short.
- **You keep memory and files alive.** The operation stores a raw address, which
  Mojo doesn't track. Hold on to the buffer and the open file until the
  completion arrives.
- **Submitting without waiting** is `submit_and_wait(wait_nr=0)`.

The operations are `Accept`, `Connect`, `Fsync`, `Nop`, `Read`, `Recv`, `Send`,
`SendZc` and `Write`. `Read` and `Recv` take a mutable span, and the sending
operations accept a read-only one. `Fd.borrow(file)` gives the descriptor of an
open file, and sockets come from `io_uring.mojix.net.socket`.
The [tests](tests/io_uring) show timeouts, sockets and
provided buffers.

### Setup options

```mojo
from io_uring import IoUring, Params
from io_uring.mojix.io_uring import IoUringSetupFlags

var params = Params()
params.flags |= IoUringSetupFlags.NO_SQARRAY
var ring = IoUring(sq_entries=128, params=params)
```

- Use each ring from one thread at a time.
- `SINGLE_ISSUER` limits submission to one task. `DEFER_TASKRUN` requires it,
  and that task must also do the waiting.
- `SQPOLL` isn't supported.

`IoUring[is_registered=True](sq_entries=16)` creates a ring with a registered
descriptor instead of an ordinary one. Create, use and destroy it on the same OS
thread. Its two memory regions are limited to 2 MiB each, and a region over
4 KiB needs a free 2 MiB huge page. It assumes 4 KiB pages, which some aarch64
kernels don't use.

### Provided buffers

With a buffer ring from `ring.create_buf_ring`, the kernel picks a buffer for
each completion. `buf.data()` borrows the received bytes as a span and `len(buf)`
is their count. Dropping the buffer returns it to the kernel. Call
`buf^.into_index()` to keep it out of circulation instead.

Dropping the buffer ring unregisters it and frees its memory. Mojo drops a value
after its last use, so end with `buf_ring^.unregister()`, which also reports a
failure, once every operation that uses the group has completed. The compiler
rejects moving the `IoUring` while its buffer ring is still in use.

`unsafe_buf` trusts you to pass a completion that owns the selected buffer and a
byte count that fits it.

## Kernel versions

| Feature | Linux |
| --- | --- |
| Rings, with a single shared mapping | 5.4 |
| `Read`, `Write`, `Send`, `Recv`, `PositionedReader`, `PositionedWriter`, both queues | 5.6 |
| Waiting with a timeout (`WaitArg`) | 5.11 |
| Alignment reported to `DirectFile` | 6.1 |
| Skipping completions for successful operations | 5.17 |
| Provided buffer rings, `SQE128` and `CQE32` | 5.19 |
| `SendZc` | 6.0 |
| `is_registered=True` | 6.5 |
| `NO_SQARRAY` | 6.6 |

See [io_uring_setup(2)](https://man7.org/linux/man-pages/man2/io_uring_setup.2.html)
and [io_uring_enter(2)](https://man7.org/linux/man-pages/man2/io_uring_enter.2.html)
for the details.

## Development

```sh
pixi run build
pixi run test
pixi run test-package
pixi run -e packaging conda-build
```

The tests submit real kernel operations and need Linux 6.6 for full coverage. On
an older kernel they print `SKIPPED` for each feature it lacks.
Filesystems differ in the direct reads they reject, so `test_direct.mojo` uses
the working directory, or `IO_URING_TEST_DIR` if set. ext4 checks the most.
`test` also runs the examples, and `test-package` checks the built package.
`conda-build` builds and tests a conda package from
[conda.recipe](conda.recipe/recipe.yaml) for the platform you
run it on, x86-64 or aarch64.

| Package | Contents |
| --- | --- |
| `io_uring` | Rings, operations, readers, writers, queues and `DirectFile` |
| `io_uring.mojix` | Typed wrappers for system calls, descriptors and sockets |
| `io_uring.linux_raw` | Linux constants, structures and raw system calls |

Before 0.2.0, `mojix` and `linux_raw` were separate top-level packages. Add the
`io_uring.` prefix to imports from either one.

[examples/pyroquet.md](examples/pyroquet.md) shows the reader in a Parquet
library. The Mojo migration incorporates compatibility work from
[Conobi's Mojo 0.26 port](https://github.com/Conobi/mojo-io-uring/tree/da7e527).

## License

Apache License v2.0 with LLVM Exceptions. See [LICENSE](LICENSE).
