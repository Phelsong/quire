# Shared C-FFI helpers with no stdlib equivalent.
#
# Everything here exists because std covers no counterpart: pthreads
# wl_shm plumbing (mmap/memfd/ftruncate), a raw-NULL source (Pointer is
# non-nullable since Mojo 1.3 — see c_null), and the char* rebind view.
#
# C string views: String.as_c_string_span() forces a NUL terminator and
# rebind reinterprets the slice as a raw char* (borrowed — lifetime of the
# source String; C callees must not retain it).
from std.ffi import (
    external_call,
    c_int,
    c_long,
    c_ulong,
    c_size_t,
    CStringSpan,
)
from std.memory import Layout, alloc, dealloc, ThinAllocation
from std.memory.pointer import Pointer


def c_null[T: AnyType]() -> Pointer[T, MutUntrackedOrigin]:
    """NULL Pointer[T] — sourced from the C boundary, not the constructor.

    Mojo 1.3 aborts `Pointer(unsafe_from_address=0)`,
    (Pointer is non-nullable by design), A NULL returned BY
    libc, however, is an ordinary pointer value. strchr over a probe
    string for a byte it cannot contain is a side-effect-free call
    to return NULL;

    `strchr` is NOT declared anywhere in the Mojo stdlib,
    cannot collide with std's own symbol declarations (the
    one-signature-per-symbol-per-module LLVM lowering rule).

    pass it to C or compare `Int(p) == 0`, nothing else.

    Every consumer here needs libc itself to see the null-check
    value — pthread defaults, libpulse optionals, etc.

    The sanctioned Mojo-side nullability is Optional[Pointer];
    c_null exists because this codebase — like the mojo-wayland package
    it mirrors — keeps raw handle fields and C-branch-on-NULL call
    sites"""
    var probe = String("quire_c_null")
    var cs = rebind[Pointer[Int8, MutUntrackedOrigin]](probe.as_c_string_span())
    var raw = external_call["strchr", Pointer[NoneType, MutUntrackedOrigin]](
        cs, c_int(1)  # \x01 never occurs in the probe string
    )
    return raw.unsafe_bitcast[T]()


def pthread_create[
    E: AnyType
](
    tid: Pointer[c_ulong, MutUntrackedOrigin],
    entry_fn: E,
    arg: Pointer[NoneType, MutUntrackedOrigin],
) -> Int32:
    """A pthread_create wrapper: `entry_fn` is the Mojo thread entry (a bare
    top-level `def`), `arg` is passed through as the entry's void*.

    Everything `arg` points at MUST be heap-allocated with a lifetime
    outliving the thread — stack_allocation memory belongs to the caller's
    frame and is clobbered once the spawning function returns (the original
    writer-thread segfault). The tid out-param may be a stack cell: libc
    writes it before pthread_create returns and the value is copied out by
    the caller."""
    return external_call["pthread_create", Int32](
        tid, c_null[NoneType](), entry_fn, arg
    )


def pthread_join(tid: c_ulong):
    """Block until the thread with pthread handle `tid` exits."""
    _ = external_call["pthread_join", Int32](tid, c_null[NoneType]())


def c_munmap(addr: Pointer[NoneType, MutUntrackedOrigin], length: Int):
    _ = external_call["munmap", Int32](addr, c_size_t(length))


def c_ftruncate(fd: Int32, length: Int) -> Int32:
    return external_call["ftruncate", Int32](fd, c_long(length))


# mmap constants (linux)
comptime PROT_READ = c_int(1)
comptime PROT_WRITE = c_int(2)
comptime MAP_SHARED = c_int(1)


def c_mmap(
    addr: Int,
    length: Int,
    prot: c_int,
    flags: c_int,
    fd: c_int,
    offset: Int,
) -> Pointer[NoneType, MutUntrackedOrigin]:
    """Is mmap(2) with ABI-exact arg widths: size_t length, int prot/flags/fd,
    off_t offset. `addr` is a hint where 0 means "kernel picks" — since
    Mojo 1.3 aborts any Pointer built from address 0, it is passed as a
    raw UInt64 (the exact void* width) instead of being
    materialized as a Pointer. Returns the mapping; failure is
    MAP_FAILED = (void*)-1, NOT a null pointer — callers must check for
    -1 (a null check never fires and a failed mmap segfaults on first
    pixel write)."""
    return external_call["mmap", Pointer[NoneType, MutUntrackedOrigin]](
        UInt64(addr),
        c_size_t(length),
        prot,
        flags,
        fd,
        c_long(offset),
    )


def c_memfd_create(name: CStringSpan, flags: UInt32) -> Int32:
    """Is memfd_create(2) — borrowed NUL-terminated name view.

    Borrowed, not leaked: the kernel consumes the name during the syscall
    only, so the view only has to outlive the call."""
    return external_call["memfd_create", Int32](
        rebind[Pointer[Int8, MutUntrackedOrigin]](name), flags
    )


struct Box[T: AnyType](Movable):
    """Owning heap block of exactly `count` Ts.

    Raw storage, not value-managing: destructors of stored values do NOT
    run at box teardown — the owner closes resources explicitly first.
    alloc() aborts on
    OOM, so there is no error path to thread through callers.

    Usage:
        var b = Box[PaSampleSpec]()            # one value, uninitialized
        b.ptr().unsafe_write(PaSampleSpec(...))
        _ = external_call[...](b.ptr(), ...)   # pass to C by pointer
        var block = Box[UInt8](count=32768)    # raw byte block
    """

    var _alloc: ThinAllocation[Self.T]
    var _count: Int

    def __init__(out self, count: Int = 1):
        self._alloc = alloc(Layout[Self.T](length=count)).into_thin()
        self._count = count

    def __init__(out self, *, deinit move: Self):
        self._alloc = move._alloc^
        self._count = move._count

    def ptr(self) -> Pointer[Self.T, MutUntrackedOrigin]:
        """Mutable storage pointer (count elements, untracked origin).

        unsafe_ptr() borrows with a tracked origin (and an immutable
        receiver makes it immutable)
        """
        return (
            self._alloc.unsafe_ptr()
            .unsafe_mut_cast[True]()
            .unsafe_origin_cast[MutUntrackedOrigin]()
        )

    def count(self) -> Int:
        return self._count

    def __deinit__(deinit self):
        var count = self._count
        dealloc(self._alloc^.unsafe_with_layout(Layout[Self.T](length=count)))
