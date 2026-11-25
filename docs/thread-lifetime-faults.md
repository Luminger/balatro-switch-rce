# A freed thread object, and the three bugs it pretended to be

A `love.thread` thread that is still leaving the engine when its last Lua
reference disappears produces crashes that point at everything except
threads. This is the signature, the mechanism read out of the shipped image,
and a correction of what was previously concluded from it.

## The signature

- `Thread Name: @string` - the engine names a thread from the runnable's
  chunk name, and a thread started from a source string is called `@string`.
- A backtrace of two engine frames and some SDK frames, nothing else. **A
  LuaJIT frame never appears in a native backtrace**, so this does NOT mean
  the fault happened early in the thread. It means the fault happened on a
  thread whose Lua frames are invisible, which is every fault on that
  thread.
- `Instruction Abort` at address `0`, or at an address that is **readable
  ASCII**: `736e65635f656771` is `"qge_cens"`, a fragment of a module path;
  `6174206120736930` is `"at a si"`. Those are Lua strings, read as
  pointers.

The ASCII is the tell. Nothing in this project ever branches to text, so a
faulting address made of text means something read a pointer out of memory
that now holds a string.

## The mechanism

From the shipped image, the engine's thread trampoline:

```
    x19 = thread_object
    x0  = [x19 + 0x10]        ; the runnable
    blr [[x0] + 0x10]         ; its virtual body - our Lua chunk, which RAN
    x20 = x19 + 0x28          ; a mutex INSIDE the thread object
    blr [[x20] + 0x10]        ; lock it            <-- the faults land here
    [x19 + 0x18] = 0          ; "no longer running"
    blr [[x20] + 0x18]        ; unlock
    ; then an atomic decrement on the runnable, and its release at vtable+8
```

So the object is used after the body returns. A thread object is refcounted
and the runnable is released by the trampoline, but the mutex is a *member*
of the thread object: holding the runnable does not keep it alive. When the
last Lua reference to the thread goes away in that window, the allocator
hands the memory out again immediately, and the exiting thread loads a
vtable pointer from whatever moved in - a zero, or a Lua string.

Two project habits opened that window on every run: a host table dropped on
stop (`host = nil`), and staging a new worker replacing the handle while the
old thread was still alive.

`launcher.worker_host` now anchors every thread it starts for the life of
the process, and `worker_host.running()` answers from the thread object
rather than from a status channel, because a worker that has said its last
word is not a worker that has finished leaving. A build that cannot answer
reports `nil`: "gone" is the answer that frees the object.

## Corrections to earlier conclusions

Three findings were recorded from faults with this signature. They were
investigated from the symptom and the symptom was not where the bug was.

1. **"A nested table does not survive a `love.thread` channel."** Recorded
   from a Data Abort at `6174206120736930` while passing a 1.2 MB table.
   The address is ASCII, so this is the signature above. Flat strings
   appeared to fix it; what actually changed was the timing and the
   allocation pattern. **Unproven as stated.** Sending a large structure
   over a channel is still a copy worth avoiding, and the sources now cross
   as an anchored region's address instead, which is better for its own
   reasons - but the channel was never shown to corrupt anything.

2. **"Source text must be dropped once compiled, on both sides."** Recorded
   from a `User Break` in `operator new`. An allocation failure is a real
   and distinct failure mode, and dropping a megabyte of source after
   compiling it is still right. But the same run also freed a live thread
   object, so this one is **confounded, not established**.

3. **"Sending the modules as separate strings fixed the channel."** It did
   not. It made the fault intermittent, which is strictly worse, and the
   intermittency is what finally pointed at a lifetime rather than a
   transport.

The fault that is actually established, by reading the image rather than by
inference: the trampoline uses the thread object after the body returns.

## What this costs to get wrong

Three investigations, two misattributed mechanisms written into comments as
fact, and a defence ("flat strings only") that papered over the real bug
while leaving it able to fire at any allocation boundary. The lesson is
narrow and worth keeping: **an ASCII fault address names the mechanism - it
says the pointer came from reused memory.** Finding out what used to live
there is cheaper than redesigning the thing that happened to be running.
