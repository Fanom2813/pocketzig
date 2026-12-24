# The JavaScript engine

Decisions of the lead for `src/plugins/jsvm`. Hooks are the reason for this project: existing `pb_hooks` must work unchanged, and lists with a hook on
every record must be fast.

- **Meaning**: as in PocketBase. The hook files run once at the start in a loader engine, which only registers handlers. A handler is kept as its source text and runs
  later in another engine, without the variables around it. `require` and `__hooks` work inside of handlers.
- **Engines**: a pool of QuickJS runtimes, each with one context. A handler call leases one, exclusively, for its whole time; a hook that triggers another hook
  leases another one. The pool grows up to a limit when all are busy, waiting goes through `Io`, idle ones above a small number are freed.
  An engine is not bound to a thread, but only its lease holder touches it.
- **Fibers**: a handler may wait (`$http.send`, a write, `e.next()`), and its fiber may continue on another thread. The JavaScript stack is on the stack of the
  fiber, so call `JS_UpdateStackTop` at the start of a lease and give zio enough stack; the engine's stack limit is set below it, so that endless recursion gives
  a JavaScript error. Thread-local state must not be kept across a wait.
- **Handlers**: compiled once for each engine on first use and kept as a function value in it, by index. No source or bytecode is parsed again on a call.
- **Records and other Go objects** are objects of a class with an opaque pointer. Methods are C functions on the prototype, written once for all, and field values
  become JavaScript values only when a script reads them. Nothing is copied into JavaScript before a call, and what was not read costs nothing.
  A property lookup of a method must be found by the engine's inline cache: no exotic `get_own_property` on records and events. Property names used often are atoms
  made once for each engine.
- **Lifetime**: the opaque pointer is valid during the handler call only. A script can keep the object in a global. So each wrapper points to a small cell that is
  cleared when the lease ends, and a method on a cleared one throws. The wrappers of one call are kept in a list and freed or cleared together.
- **Errors**: a JavaScript exception becomes a Zig error with its message and stack; an `ApiError`, `BadRequestError` and so on keeps status and data on the way through
  `e.next()` in both directions. Zig errors become exceptions with PocketBase's text.
- **Limits**: memory limit for each engine, an interrupt handler for handlers that run too long after the client is gone or the server stops.
- **C** stays in `src/plugins/jsvm/engine.zig`. The bindings use its Zig functions and `comptime` tables: name, function, argument count. Arguments and results are converted by
  one comptime function from the Zig function's signature.
