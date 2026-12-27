# repl-backend-python

Python backend for [`repl-protocol`](https://github.com/egao1980/repl-protocol): a live Python process you drive from Lisp with the same CLOS API as a live Lisp image. Eval with state, output, interrupt, a debugger with frames, stepping, inspector, look-up, redefinition, trace.

- Works with Python 3.9 and newer. Tested on 3.9, 3.12, 3.13, 3.14, 3.15 and free-threaded 3.15 (macOS). CI runs the suite on Linux, macOS and Windows with the runner's Python.
- The Python side is one file, `python/repl_server.py`, standard library only. It does for Python what Swank does for Lisp.
- Lisp and the helper talk over a loopback TCP socket, one JSON object per line (`json-protocol`, `io-socket`).
- Alpha: the API follows repl-protocol 0.6, which is new as well.

```lisp
(asdf:load-system "repl-backend-python")
(asdf:load-system "process-backend-uiop")
(process-backend-uiop:use-uiop-process-backend)

(defvar *py* (stack-repl:repl-spawn (repl-backend-python:make-python-backend)))

(stack-repl:repl-eval *py* "import math
math.sqrt(16)")                                  ; → #<EVAL-RESULT 4.0>
(stack-repl:repl-eval *py* "x = 41")
(stack-repl:repl-eval *py* "x + 1")              ; → #<EVAL-RESULT 42>
(stack-repl:repl-disconnect *py* :kill t)
```

Another interpreter: `(make-python-backend :command '("uv" "run" "python"))` or `'("/path/to/venv/bin/python")`. `repl-spawn` also takes `:directory`, `:env` and `:timeout`.

## Fix and retry

An error does not end the request. `repl-eval` returns a `debugger-state`; the frames of the failed call stay alive in the Python process, and you can look around, fix the code and run it again.

```lisp
(stack-repl:repl-compile-string *py* "def ratio(a, b):
    return a / b")

(stack-repl:repl-eval *py* "ratio(1, 0) + 1")
;; → #<PYTHON-DEBUGGER-STATE level 1 thread MainThread: ZeroDivisionError: division by zero>
;;   restarts: 0 ABORT, 1 RETRY

(stack-repl:repl-backtrace *py*)            ; ratio (<repl-compile-3>:2): return a / b ...
(stack-repl:repl-frame-locals *py* 0)       ; a = 1, b = 0
(stack-repl:repl-eval-in-frame *py* 0 "a + b")   ; → "1"

;; fix the function while the stop is open
(stack-repl:repl-compile-string *py* "def ratio(a, b):
    return a / b if b else 0")

(stack-repl:repl-invoke-restart *py* 1)     ; RETRY → #<EVAL-RESULT 1>
```

## What you get

| Capability | In Python |
|------------|-----------|
| `:eval` `:output` | Code runs as in the interactive interpreter. The value of a last expression is the one value, printed with `repr`. `None` and statements give no values. `_` holds the last value. Top-level `await` works. |
| `:interrupt` | `repl-interrupt` raises `KeyboardInterrupt` in the running code. It also ends a `time.sleep`. |
| `:eval-context` `:namespaces` | `:context "json"` (or `:package`) runs the code in that module's namespace. The default is `__main__`. A module that is not loaded yet gets imported. |
| `:load-unit` `:reload-unit` | `repl-load-system "name"` imports a module; a second call reloads it. A path to a `.py` file works too: its directory joins `sys.path` and the module is named after the file. The top name is bound in `__main__`. |
| `:compile-string` `:compile-file` `:compiler-notes` | `repl-compile-string code :filename f :line n` defines code with the line numbers of the file, so tracebacks and `inspect` point at the right place. `:position` (a character offset) works when the helper can read the file. A `SyntaxError` is a note with file and line; warnings are notes too. |
| `:redefine-function` `:redefine-class-in-place` | A new `def` replaces the module's function. A class that already exists in the module is patched in place: old instances and subclasses see the new methods. |
| `:break-on-error` `:backtrace` `:frame-locals` `:frame-source` `:eval-in-frame` | An uncaught exception is a stop with restarts `ABORT` and `RETRY`. Frames come from the traceback, innermost first. An error inside `repl-eval-in-frame` opens a deeper level. |
| `:step` | `breakpoint()` in your code is a live stop with restarts `ABORT` and `CONTINUE`. `repl-step conn frame :mode :into / :next / :out` moves line by line. |
| `:inspect` `:inspect-frame-var` `:inspect-condition` | Views with the type, items or elements (first 100) and attributes; `repl-inspect-part` goes deeper, `repl-inspector-pop` / `-next` move in the history. Views run no code of the object: a property is listed, not called. |
| `:describe` `:documentation` `:arglist` `:completions` `:apropos` `:find-definitions` | Dotted names, read from type and instance dictionaries. A look-up never imports: a `:context` module that is not loaded signals `repl-remote-error` ("module X is not loaded; load it first"). It never runs code of your objects either (see below). |
| `:trace-function` `:trace-values` `:trace-all` | `repl-trace conn "pkg.func"` wraps one function. `repl-trace conn :all` reports every Python-level call made during evaluations. Entries are `:trace` events: `0: add(4, b=4)`, `0: add returned 8`, `0: add raised TypeError(...)`. With `:all` the exception itself needs Python 3.12; before, `add raised an exception`. |
| `:threads` | `threading.enumerate()`. |

Missing on purpose: `:restarts` (Python has none of its own), `:restart-frame`, `:return-from-frame`, `:patch-live-frame`, `:inspect-actions`, `:xref`, `:macroexpand`, `:kill-thread`, `:channels`. These operations signal `repl-not-supported`.

## Good to know

- **Two kinds of stops.** An error stop is post-mortem: the frames are kept for reading and for `repl-eval-in-frame`, and `RETRY` runs the whole request again. A `breakpoint()` stop is live: the code waits at that line, so it can step and continue. `debugger-state-kind` says which (`:error`, `:break`, `:step`).
- **Code that does not parse** gives an aborted `eval-result` with the `SyntaxError` as its reason. So does an error with no frame of your own code (a module that does not exist).
- **`exit()`** in an evaluation is a stop like any other exception. The session ends with `repl-disconnect`.
- **Output.** `sys.stdout` and `sys.stderr` writes of an evaluation come back in its result. Writes to fd 1 and 2 (child processes, C code) are captured as well. Other threads' output arrives as `:output` events and in `repl-output`. Output written before a stop is the stop's `debugger-state-output` (0.5.0) and goes to `repl-output`; the result after a restart has the rest. `input()` raises `EOFError`.
- **One evaluation at a time.** The helper runs code on Python's main thread. Several Lisp threads can share a connection: requests queue up, replies are routed by id, and a stop belongs to the request that raised it. `repl-interrupt`, `repl-connection-info` and `repl-list-threads` answer while code runs.
- **Concurrent calls (0.4.0).** `repl-concurrent-p` is true: repl-protocol 0.11.1 lets calls from several threads through side by side; debugger calls still take turns (repl-protocol#60).
- **Lean start-up (0.4.1).** The helper imports no `asyncio`, `argparse`, `platform` or `secrets` before it reports its port (`asyncio` loads on the first top-level `await`). On a cold or busy disk (Windows CI) every stdlib file it reads delays `repl-spawn`.
- **Timeouts.** `repl-eval ... :timeout s` signals `repl-timeout` with restarts `keep-waiting` and `interrupt`. If you unwind, the request is abandoned; a stop it ends in later still shows in `repl-debugger-state`.
- **Reload** compiles the module again from its source each time. It reloads the named module only, as `importlib.reload` does.
- **Live frames.** Assigning to a local with `repl-eval-in-frame` changes the running frame on Python 3.13 and newer (PEP 667).
- **Class patching** covers `repl-compile-string` (and classes of the same module). A class with a different metaclass or layout cannot be patched; you get a warning note and the new class.
- **Look-ups do not import (0.1.2).** `repl-describe`, `repl-documentation`, `repl-arglist`, `repl-completions`, `repl-apropos`, `repl-find-definitions` and `repl-trace` take their `:context` from `sys.modules` only. `repl-eval`, `repl-compile-string`, `repl-inspect` and `repl-load-system` still import: they run code anyway (`repl-inspect` evaluates its code; the view of the value then runs none).
- **Look-ups run no code of your objects (0.3.0).** Look-ups and inspector views read type and instance dictionaries only. No `__repr__`, property, `__getattr__`, `__getattribute__`, `__dir__`, `__signature__`, `__wrapped__` or metaclass hook runs. What would need one is named: `p.boom: a property, getting it runs code (value not shown)`, `<P object at 0x… (repr not run)>`, "p has no attribute zzz; P.__getattr__ is not run in a look-up, use eval". Completions list dictionary names, so names that only `__dir__` or `__getattr__` provide are missing. `repl-eval` is unchanged: it prints with `repr`.
- **If the helper dies**, waiting and later calls signal `repl-connection-error`. The listener gets `:closed` with a reason, once (0.2.0, repl-protocol 0.6.0): the process exited or was killed, or its socket closed. `repl-disconnect` sends none. `repl-disconnect conn :kill t` kills the process and what it started.

## Attach to a running helper

```sh
python3 python/repl_server.py --port 4555 --token my-secret --keep
```

```lisp
(stack-repl:repl-connect (repl-backend-python:make-python-backend) :port 4555 :token "my-secret")
```

- The token is required: whoever has it can run code in the process. Without `--token` the helper makes one and prints it. A spawned helper writes port and token to a private file that the client reads and deletes.
- `--keep` keeps the session when the client leaves. Without it the helper exits with its client.
- The helper listens on `127.0.0.1` only (`--host` changes that; mind the above).

## Tests

```sh
cl-repo test
REPL_BACKEND_PYTHON_COMMAND=/usr/bin/python3 cl-repo test   # another interpreter
```

The suite runs `repl-protocol/conformance:run-capability-conformance` with Python phrases, then its own tests. Without `python3` on `PATH` the tests are skipped.

## License

MIT
