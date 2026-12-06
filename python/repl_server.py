#!/usr/bin/env python3
"""Helper process of repl-backend-python: a live Python session over a socket.

It plays the role Swank plays for a Lisp image. Standard library only,
Python 3.9 or newer.

Wire: one JSON object per line, UTF-8, over a loopback TCP socket.

    client -> helper   {"id": N, "op": NAME, ...arguments}
    helper -> client   {"id": N, "value": V}                 plain answer
                       {"id": N, "result": {...}}            a run finished
                       {"id": N, "debug": {...}, "output": S} a run stopped
                       {"id": N, "error": {"kind": K, "message": M}}
                       {"event": "output" | "trace" | "closed", ...}

Every request gets exactly one reply. The first request must be "hello" with
the token. A run (eval, load, compile, frame-eval, restart, step) that stops
replies with "debug"; the "restart" or "step" request that resumes it gets the
run's next outcome.

Threads: the main thread runs user code (so SIGINT reaches it), one thread
reads requests, one writes replies, one pumps what is written to fd 1 and 2.
"""

import argparse
import ast
import asyncio
import builtins
import codecs
import collections
import faulthandler
import functools
import importlib
import importlib.util
import inspect
import io
import itertools
import json
import linecache
import os
import platform
import queue
import reprlib
import rlcompleter
import secrets
import signal
import socket
import sys
import threading
import time
import traceback
import types
import warnings

try:
    import select
except ImportError:  # pragma: no cover
    select = None

if sys.version_info < (3, 9):
    sys.exit("repl_server.py needs Python 3.9 or newer, this is %s" % platform.python_version())

SERVER_VERSION = "0.1.0"
RESULT = "__repl_value__"
PART_CAP = 100          # inspector: items, elements and attributes shown
RESULT_CAP = 256        # eval values kept for the inspector
STOP_CAP = 50           # debugger stops kept
SOURCE_CAP = 500        # eval sources kept for tracebacks
NOREPLY = object()
ABORT = ["ABORT", "Give up this evaluation"]
RETRY = ["RETRY", "Run the same code again"]
CONTINUE = ["CONTINUE", "Go on from the breakpoint"]

_short = reprlib.Repr()
_short.maxstring = _short.maxother = 200
_short.maxlong = 100
_short.maxlist = _short.maxtuple = _short.maxset = _short.maxfrozenset = 20
_short.maxdict = _short.maxdeque = _short.maxarray = 20
_short.maxlevel = 4


def short(obj):
    """A repr that is bounded in size and never raises."""
    try:
        return _short.repr(obj)
    except Exception as exc:  # a broken __repr__
        return "<repr failed: %s>" % type(exc).__name__


def full(obj):
    try:
        return repr(obj)
    except Exception as exc:
        return "<repr failed: %s: %s>" % (type(exc).__name__, exc)


def error_text(exc):
    """The last line(s) of a traceback: 'ZeroDivisionError: division by zero'."""
    try:
        return "".join(traceback.format_exception_only(type(exc), exc)).strip()
    except Exception:
        return type(exc).__name__


def type_name(cls):
    module = getattr(cls, "__module__", None)
    name = getattr(cls, "__qualname__", getattr(cls, "__name__", str(cls)))
    return name if module in (None, "builtins", "__main__") else "%s.%s" % (module, name)


class _Abort(BaseException):
    """Unwinds a stopped run."""


class _Refused(Exception):
    """Code that does not parse: the run ends aborted, there is nothing to debug."""


class _Fail(Exception):
    """A request that cannot be served: becomes an "error" reply."""

    def __init__(self, kind, message, **extra):
        super().__init__(message)
        self.data = dict(extra, kind=kind, message=message)


class Activation:
    """One run of user code and the request that waits for its outcome."""

    def __init__(self, reply_id, thunk, parent=None):
        self.reply_id = reply_id    # None: nobody waits (closed by a cascade)
        self.thunk = thunk
        self.parent = parent        # the stop whose frame this run evaluates in
        self.output = []

    def take_output(self):
        text = "".join(self.output)
        del self.output[:]
        return text


class Stop:
    """A debugger stop: an error with its traceback, or a live breakpoint."""

    def __init__(self, kind, text, type_name, frames, act, exc=None, live=False):
        self.sid = 0
        self.level = 0
        self.kind = kind            # "error" | "break" | "step"
        self.text = text
        self.type_name = type_name
        self.frames = frames        # [(frame, lineno)], innermost first
        self.act = act
        self.exc = exc
        self.live = live            # the frames are still running
        self.parent = act.parent
        self.resume = None          # ("abort",) ("continue",) ("step", mode, frame)
        self.restarts = [ABORT, CONTINUE] if live else [ABORT, RETRY]
        self.thread = threading.current_thread().name


class _Bytes(io.RawIOBase):
    """sys.stdout.buffer: bytes written here are output too."""

    def __init__(self, server):
        self.server = server
        self.decoder = codecs.getincrementaldecoder("utf-8")("replace")

    def writable(self):
        return True

    def write(self, data):
        data = bytes(data)
        self.server.note_output(self.decoder.decode(data))
        return len(data)


class _Out(io.TextIOBase):
    """sys.stdout / sys.stderr of the session."""

    def __init__(self, server, fd):
        self.server = server
        self.fd = fd
        self.buffer = _Bytes(server)

    encoding = "utf-8"
    errors = "replace"

    def writable(self):
        return True

    def isatty(self):
        return False

    def fileno(self):
        return self.fd

    def write(self, text):
        if not isinstance(text, str):
            raise TypeError("write() argument must be str, not %s" % type(text).__name__)
        self.server.note_output(text)
        return len(text)

    def flush(self):
        pass


def _here():
    return sys._getframe(0).f_code.co_filename


HERE = _here()
IMPORTLIB = os.path.dirname(os.path.abspath(importlib.__file__)) + os.sep


def user_frame_p(frame):
    """True for frames of the session's code: the helper and importlib are hidden."""
    name = frame.f_code.co_filename
    return (name != HERE and not name.startswith("<frozen importlib")
            and not name.startswith(IMPORTLIB))


def code_name(code):
    return getattr(code, "co_qualname", code.co_name)


def frame_text(frame, lineno):
    code = frame.f_code
    source = linecache.getline(code.co_filename, lineno, frame.f_globals).strip()
    text = "%s (%s:%d)" % (code_name(code), os.path.basename(code.co_filename), lineno)
    return "%s: %s" % (text, source) if source else text


def patch_class(old, new):
    """Make OLD behave as NEW, in place, so existing instances see the change."""
    if type(old) is not type(new):
        raise TypeError("the metaclass changed")
    if old.__bases__ != new.__bases__:
        old.__bases__ = new.__bases__
    skip = ("__dict__", "__weakref__")

    def rebind(value):
        # zero-argument super() reads the __class__ cell: point it at OLD
        value = getattr(value, "__func__", value)
        for part in (value, getattr(value, "fget", None), getattr(value, "fset", None),
                     getattr(value, "fdel", None)):
            for cell in getattr(part, "__closure__", None) or ():
                try:
                    if cell.cell_contents is new:
                        cell.cell_contents = old
                except ValueError:  # an empty cell
                    pass

    for name in list(vars(old)):
        if name not in vars(new) and name not in skip:
            delattr(old, name)
    for name, value in list(vars(new).items()):
        if name in skip:
            continue
        rebind(value)
        setattr(old, name, value)


class Server:
    def __init__(self, listener, token, keep=False, log=None):
        self.listener = listener
        self.token = token
        self.keep = keep
        self.log = log or sys.stderr
        self.main = threading.main_thread()
        self.requests = queue.SimpleQueue()
        self.outgoing = queue.SimpleQueue()
        self.conn = None
        self.generation = 0
        self.acts = []              # running activations, innermost last
        self.stops = []             # active stops, innermost last
        self.live = []              # live stops in stack order
        self.in_user = 0            # > 0 while the main thread runs user code
        self.counter = itertools.count(1)
        self.results = collections.OrderedDict()
        self.sources = collections.deque()
        self.history = []           # inspector
        self.position = -1
        self.parts = []
        self.traced = {}            # (context, name) -> (owner, attr, raw, new)
        self.trace_all = False
        self.trace_depth = 0
        self.profiling = False
        self.muted = 0              # > 0 while the helper formats trace text
        self.step = None            # [mode, frame] while stepping
        self.pipe = None
        self.pipe_lock = threading.Lock()
        self.pipe_decoder = codecs.getincrementaldecoder("utf-8")("replace")
        self.namespace_main = types.ModuleType("__main__")
        self.ops = {name[3:].replace("_", "-"): getattr(self, name)
                    for name in dir(self) if name.startswith("op_")}

    # --- start-up ---------------------------------------------------------

    def install(self, capture_fds=True):
        """Take over __main__, the standard streams, SIGINT and breakpoint()."""
        sys.modules["repl_server"] = sys.modules.get("__main__")
        sys.modules["__main__"] = self.namespace_main
        if sys.path and os.path.abspath(sys.path[0] or ".") == os.path.dirname(os.path.abspath(HERE)):
            sys.path[0] = ""        # the working directory, as in the interactive interpreter
        null = os.open(os.devnull, os.O_RDONLY)
        os.dup2(null, 0)
        os.close(null)
        sys.stdin = open(os.devnull, "r")
        if capture_fds:
            self.capture_fds()
        sys.stdout = _Out(self, 1)
        sys.stderr = _Out(self, 2)
        sys.breakpointhook = self.on_breakpoint
        signal.signal(signal.SIGINT, self.on_sigint)

    def capture_fds(self):
        """What the process writes to fd 1 and 2 (subprocesses, C code) is output."""
        read_end, write_end = os.pipe()
        os.dup2(write_end, 1)
        os.dup2(write_end, 2)
        os.close(write_end)
        self.pipe = read_end
        threading.Thread(target=self.pump, name="repl-server fd pump", daemon=True).start()

    def start(self):
        threading.Thread(target=self.writer, name="repl-server writer", daemon=True).start()
        threading.Thread(target=self.acceptor, name="repl-server reader", daemon=True).start()
        self.serve()

    def complain(self, text):
        try:
            self.log.write(text.rstrip("\n") + "\n")
            self.log.flush()
        except Exception:
            pass

    # --- output -----------------------------------------------------------

    def note_output(self, text):
        """Text written through sys.stdout / sys.stderr."""
        if not text:
            return
        if threading.current_thread() is self.main and self.acts:
            self.drain_fds()
            self.acts[-1].output.append(text)
        else:
            self.send({"event": "output", "text": text})

    def fd_output(self, text):
        """Text written to fd 1 or 2: it belongs to the run in progress, if any."""
        if not text:
            return
        try:
            self.acts[-1].output.append(text)
        except IndexError:
            self.send({"event": "output", "text": text})

    def pump(self):
        while True:
            if select is not None and os.name == "posix":
                select.select([self.pipe], [], [])
                with self.pipe_lock:
                    if not select.select([self.pipe], [], [], 0)[0]:
                        continue    # the main thread drained it
                    data = os.read(self.pipe, 65536)
                    self.fd_output(self.pipe_decoder.decode(data))
            else:
                data = os.read(self.pipe, 65536)
                with self.pipe_lock:
                    self.fd_output(self.pipe_decoder.decode(data))
            if not data:
                return

    def drain_fds(self):
        """Collect now what is already in the fd pipe, to keep output in order."""
        if self.pipe is None or select is None or os.name != "posix":
            return
        with self.pipe_lock:
            while select.select([self.pipe], [], [], 0)[0]:
                data = os.read(self.pipe, 65536)
                if not data:
                    break
                self.fd_output(self.pipe_decoder.decode(data))

    # --- wire -------------------------------------------------------------

    def send(self, message):
        self.outgoing.put((self.generation, message))

    def reply(self, rid, body):
        if rid is not None:
            body["id"] = rid
            self.send(body)

    def writer(self):
        held = None
        while True:
            generation, message = held or self.outgoing.get()
            held = None
            if message.get("event") == "output":
                texts = [message["text"]]
                while True:         # one event for a burst of writes
                    try:
                        nxt = self.outgoing.get_nowait()
                    except queue.Empty:
                        break
                    if nxt[0] == generation and nxt[1].get("event") == "output":
                        texts.append(nxt[1]["text"])
                    else:
                        held = nxt
                        break
                message = {"event": "output", "text": "".join(texts)}
            conn = self.conn
            if conn is None or generation != self.generation:
                continue
            try:
                data = json.dumps(message, ensure_ascii=False).encode("utf-8", "replace")
                conn.sendall(data + b"\n")
            except (OSError, ValueError, TypeError) as exc:
                self.complain("repl-server: cannot send: %s" % exc)

    def acceptor(self):
        while True:
            conn, _ = self.listener.accept()
            conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            served = False
            try:
                served = self.converse(conn)
            except Exception:
                served = self.conn is not None
                self.complain(traceback.format_exc())
            finally:
                self.conn = None
                self.generation += 1
                try:
                    conn.close()
                except OSError:
                    pass
            if not served:
                continue            # a stranger without the token
            if not self.keep:
                os._exit(0)
            self.requests.put({"op": "-gone"})

    def converse(self, conn):
        lines = conn.makefile("rb")
        hello = self.parse(lines.readline())
        if (hello is None or hello.get("op") != "hello"
                or not secrets.compare_digest(str(hello.get("token", "")), self.token)):
            conn.sendall(json.dumps({"id": (hello or {}).get("id"),
                                     "error": {"kind": "protocol", "message": "bad hello or token"}}
                                    ).encode() + b"\n")
            return False
        self.conn = conn
        self.reply(hello.get("id"), {"value": self.info()})
        for line in lines:
            request = self.parse(line)
            if request is None:
                self.send({"event": "error", "message": "not a JSON object: %r" % line[:200]})
            elif request.get("op") == "interrupt":
                self.interrupt()
                self.reply(request.get("id"), {"value": True})
            elif request.get("op") == "info":
                self.reply(request.get("id"), {"value": self.info()})
            elif request.get("op") == "threads":    # also while a run is busy
                self.reply(request.get("id"), {"value": self.op_threads(request)})
            else:
                self.requests.put(request)
        return True

    @staticmethod
    def parse(line):
        try:
            value = json.loads(line.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return None
        return value if isinstance(value, dict) else None

    def info(self):
        return {"pid": os.getpid(),
                "implementation": platform.python_implementation(),
                "version": platform.python_version(),
                "server_version": SERVER_VERSION,
                "context": "__main__",
                "executable": sys.executable,
                "features": [sys.platform, os.name, platform.machine(),
                             "python%d.%d" % sys.version_info[:2]]}

    # --- interrupt --------------------------------------------------------

    def interrupt(self):
        """From the reader thread: raise KeyboardInterrupt in the main thread."""
        if hasattr(signal, "pthread_kill"):
            signal.pthread_kill(self.main.ident, signal.SIGINT)  # also ends a sleep
        else:
            # Windows: the C handler also sets the event time.sleep waits on;
            # _thread.interrupt_main() only sets the flag
            signal.raise_signal(signal.SIGINT)

    def on_sigint(self, signum, frame):
        if self.in_user > 0:
            raise KeyboardInterrupt
        if self.conn is None:       # Ctrl-C on an idle helper nobody uses
            os._exit(130)

    # --- the main loop ----------------------------------------------------

    def serve(self, stop=None):
        """Serve requests: forever, or until live STOP is told how to resume."""
        while stop is None or stop.resume is None:
            if stop is None:
                self.in_user = 0
            request = self.requests.get()
            try:
                self.handle(request)
            except _Abort:
                pass
            except BaseException:   # the helper must outlive its own bugs
                self.complain(traceback.format_exc())
                self.reply(request.get("id"),
                           {"error": {"kind": "remote", "message": "helper failure, see its log"}})

    def handle(self, request):
        rid = request.get("id")
        op = self.ops.get(request.get("op"))
        if op is None:
            self.reply(rid, {"error": {"kind": "protocol",
                                       "message": "unknown op %r" % request.get("op")}})
            return
        try:
            value = op(request)
        except _Fail as failure:
            self.reply(rid, {"error": failure.data})
        except Exception as exc:
            self.reply(rid, {"error": {"kind": "remote", "message": error_text(exc)}})
        else:
            if value is not NOREPLY:
                self.reply(rid, {"value": value})

    def run(self, act):
        """Run ACT; reply with its result or with the stop it ended in."""
        outcome = None
        profile = sys.getprofile()
        self.acts.append(act)
        try:
            if not self.live and len(self.acts) == 1:
                self.trace_depth = 0
            if self.trace_all:
                sys.setprofile(self.profiler)
            self.in_user += 1
            try:
                outcome = ("ok", act.thunk())
            finally:
                self.in_user -= 1
        except _Abort:
            outcome = ("aborted", "aborted")
        except _Refused as exc:
            outcome = ("aborted", str(exc))
        except BaseException as exc:
            outcome = ("error", exc)
        finally:
            sys.setprofile(profile)
            sys.settrace(None)
            self.step = None
        self.drain_fds()
        self.acts.pop()
        output = act.take_output()
        if act.reply_id is None:
            if output:
                self.send({"event": "output", "text": output})
            return
        kind, value = outcome
        if kind == "error":
            stop = self.post_mortem(value, act)
            if stop is not None:
                self.reply(act.reply_id, {"debug": self.describe(stop), "output": output})
                return
            kind, value = "aborted", error_text(value)
        if kind == "aborted":
            self.reply(act.reply_id, {"result": {"aborted": True, "reason": value, "output": output}})
            return
        tag, payload = value
        if tag == "compile":
            self.reply(act.reply_id, {"result": {"compile": payload, "output": output}})
        else:
            result = {"values": [], "output": output}
            if payload is not None:
                rid = next(self.counter)
                self.results[rid] = payload
                while len(self.results) > RESULT_CAP:
                    self.results.popitem(last=False)
                builtins._ = payload
                result["values"] = [full(payload)]
                result["id"] = rid
            self.reply(act.reply_id, {"result": result})

    # --- running code -----------------------------------------------------

    def namespace(self, context):
        """Globals of module CONTEXT (imported when needed); default __main__."""
        if not context or context == "__main__":
            return self.namespace_main.__dict__
        module = sys.modules.get(context) or importlib.import_module(context)
        return module.__dict__

    def loaded_namespace(self, context):
        """Globals of module CONTEXT when it is already loaded; default __main__.
        Look-ups use this: they never import, so they never run a module's code."""
        if not context or context == "__main__":
            return self.namespace_main.__dict__
        module = sys.modules.get(context)
        if module is None:
            raise _Fail("remote", "module %s is not loaded; load it first" % context)
        return module.__dict__

    def remember_source(self, code, prefix="repl"):
        """A file name for CODE that tracebacks and inspect can read lines from."""
        name = "<%s-%d>" % (prefix, next(self.counter))
        self.register_source(name, code)
        return name

    def register_source(self, name, code):
        linecache.cache[name] = (len(code), None, code.splitlines(True), name)
        self.sources.append(name)
        while len(self.sources) > SOURCE_CAP:
            linecache.cache.pop(self.sources.popleft(), None)

    def execute(self, code, globals_, filename, locals_=None, top_await=True):
        """Run statements; the value of a trailing expression is the result."""
        self.muted += 1             # the compiler is not the session's code
        try:
            tree = ast.parse(code, filename, "exec")
            last = tree.body[-1] if tree.body else None
            capture = isinstance(last, ast.Expr)
            if capture:
                assign = ast.Assign(targets=[ast.Name(id=RESULT, ctx=ast.Store())], value=last.value)
                ast.copy_location(assign, last)
                ast.fix_missing_locations(assign)
                tree.body[-1] = assign
            flags = ast.PyCF_ALLOW_TOP_LEVEL_AWAIT if top_await else 0
            compiled = compile(tree, filename, "exec", flags=flags, dont_inherit=True)
        except SyntaxError as exc:
            raise _Refused(error_text(exc)) from None
        finally:
            self.muted -= 1
        target = globals_ if locals_ is None else locals_
        try:
            if compiled.co_flags & inspect.CO_COROUTINE:
                asyncio.run(eval(compiled, globals_, locals_))
            else:
                exec(compiled, globals_, locals_)
        finally:
            value = target.pop(RESULT, None)
        return value

    def op_eval(self, request):
        code = request.get("code", "")
        context = request.get("context")
        filename = self.remember_source(code)

        def thunk():
            return "value", self.execute(code, self.namespace(context), filename)

        self.run(Activation(request.get("id"), thunk))
        return NOREPLY

    def load_unit(self, name):
        """Import module NAME, or the .py file NAME; reload when already loaded."""
        importlib.invalidate_caches()
        path = None
        if name.endswith(".py") or os.sep in name or (os.altsep and os.altsep in name):
            path = os.path.abspath(name)
            directory, base = os.path.split(path)
            name = os.path.splitext(base)[0]
            if directory not in sys.path:
                sys.path.insert(0, directory)
        module = sys.modules.get(name)
        if module is not None and path is not None:
            known = getattr(module, "__file__", None)
            if not known or os.path.abspath(known) != path:
                module = None       # another module had the name
        self.drop_bytecode(name, path or getattr(module, "__file__", None))
        if module is not None:
            module = importlib.reload(module)
        elif path is not None:
            spec = importlib.util.spec_from_file_location(name, path)
            if spec is None:
                raise ImportError("cannot load %s" % path)
            module = importlib.util.module_from_spec(spec)
            sys.modules[name] = module
            try:
                spec.loader.exec_module(module)
            except BaseException:
                sys.modules.pop(name, None)
                raise
        else:
            module = importlib.import_module(name)
        head = name.split(".")[0]
        self.namespace_main.__dict__[head] = sys.modules.get(head, module)
        return module

    @staticmethod
    def drop_bytecode(name, path):
        """The unit is compiled again from its source: a .pyc is matched by a
        whole-second mtime and the size, which a quick edit does not change."""
        try:
            if path is None:
                spec = importlib.util.find_spec(name)
                path = spec.origin if spec is not None and spec.has_location else None
            if path and path.endswith(".py"):
                os.remove(importlib.util.cache_from_source(path))
        except (OSError, ImportError, ValueError, AttributeError, NotImplementedError):
            pass

    def op_load(self, request):
        name = request["name"]

        def thunk():
            self.load_unit(name)
            return "value", None

        self.run(Activation(request.get("id"), thunk))
        return NOREPLY

    def start_line(self, filename, position, line):
        """1-based line where a compiled string starts in FILENAME."""
        if line:
            return max(1, int(line))
        if filename and position and os.path.isfile(filename):
            with open(filename, "r", encoding="utf-8", errors="replace", newline="") as source:
                return source.read(int(position)).count("\n") + 1
        return 1

    @staticmethod
    def note(severity, message, filename, lineno):
        return {"severity": severity, "message": message, "file": filename, "line": lineno}

    def compile_source(self, code, filename, first, notes):
        """→ (code object, tree), or None with an error note. Lines start at FIRST."""
        shift = first - 1
        self.muted += 1
        try:
            return self.compile_quietly(code, filename, first, shift, notes)
        finally:
            self.muted -= 1

    def compile_quietly(self, code, filename, first, shift, notes):
        with warnings.catch_warnings(record=True) as caught:
            warnings.simplefilter("always")
            try:
                tree = ast.parse(code, filename, "exec")
            except SyntaxError as exc:
                notes.append(self.note("error", error_text(exc), filename, (exc.lineno or 1) + shift))
                tree = None
        for warning in caught:
            notes.append(self.note("warning", str(warning.message), filename,
                                   (warning.lineno or 1) + shift))
        if tree is None:
            return None
        ast.increment_lineno(tree, shift)
        with warnings.catch_warnings(record=True) as caught:
            warnings.simplefilter("always")
            try:
                compiled = compile(tree, filename, "exec", dont_inherit=True)
            except SyntaxError as exc:
                notes.append(self.note("error", error_text(exc), filename, exc.lineno or first))
                compiled = None
        for warning in caught:
            notes.append(self.note("warning", str(warning.message), filename, warning.lineno or first))
        return None if compiled is None else (compiled, tree)

    def define(self, compiled, tree, namespace, notes, filename):
        """Exec COMPILED in NAMESPACE; a class that existed is patched in place."""
        module = namespace.get("__name__")
        before = {}
        for node in tree.body:
            if isinstance(node, ast.ClassDef):
                old = namespace.get(node.name)
                if isinstance(old, type) and old.__module__ == module:
                    before[node.name] = (old, node.lineno)
        exec(compiled, namespace)
        for name, (old, lineno) in before.items():
            new = namespace.get(name)
            if not isinstance(new, type) or new is old:
                continue
            try:
                patch_class(old, new)
                namespace[name] = old
            except (TypeError, AttributeError) as exc:
                notes.append(self.note(
                    "warning", "class %s is new, it could not be patched in place (%s): "
                    "existing instances keep the old class" % (name, exc), filename, lineno))

    def op_compile(self, request):
        code = request.get("code", "")
        context = request.get("context")
        filename = request.get("filename")
        first = self.start_line(filename, request.get("position"), request.get("line"))
        if not filename:
            filename = self.remember_source(code, "repl-compile")
        elif os.path.isfile(filename):
            linecache.checkcache(filename)
        else:                       # not on disk: keep the text, at its lines
            self.register_source(filename, "\n" * (first - 1) + code)

        def thunk():
            notes = []
            started = time.perf_counter()
            done = self.compile_source(code, filename, first, notes)
            if done is not None:
                self.define(done[0], done[1], self.namespace(context), notes, filename)
            return "compile", {"success": done is not None, "notes": notes, "loaded": done is not None,
                               "duration": time.perf_counter() - started}

        self.run(Activation(request.get("id"), thunk))
        return NOREPLY

    def op_compile_file(self, request):
        path = os.path.abspath(request["path"])
        load = bool(request.get("load"))

        def thunk():
            notes = []
            started = time.perf_counter()
            with open(path, "rb") as source:
                code = source.read()
            linecache.checkcache(path)
            done = self.compile_source(code, path, 1, notes)
            if done is not None and load:
                self.load_unit(path)
            return "compile", {"success": done is not None, "notes": notes,
                               "loaded": done is not None and load,
                               "duration": time.perf_counter() - started}

        self.run(Activation(request.get("id"), thunk))
        return NOREPLY

    # --- debugger ---------------------------------------------------------

    def push_stop(self, stop):
        stop.sid = next(self.counter)
        stop.level = max([s.level for s in self.stops], default=0) + 1
        self.stops.append(stop)
        if stop.live:
            self.live.append(stop)
        old = [s for s in self.stops if not s.live]
        if len(old) > STOP_CAP:
            self.close_stop(old[0])
        return stop

    def post_mortem(self, exc, act):
        """A stop for EXC, or None when no frame of the session's code is in it."""
        frames = []
        tb = exc.__traceback__
        while tb is not None:
            if user_frame_p(tb.tb_frame):
                frames.append((tb.tb_frame, tb.tb_lineno))
            tb = tb.tb_next
        if not frames:
            return None
        frames.reverse()
        return self.push_stop(Stop("error", error_text(exc), type_name(type(exc)), frames, act, exc=exc))

    def describe(self, stop):
        return {"id": stop.sid, "level": stop.level, "kind": stop.kind,
                "condition": stop.text, "type": stop.type_name, "thread": stop.thread,
                "restarts": stop.restarts,
                "frames": self.frame_list(stop, 0, 100)}

    @staticmethod
    def frame_list(stop, start, end):
        return [{"index": i, "description": frame_text(frame, lineno)}
                for i, (frame, lineno) in list(enumerate(stop.frames))[start:end]]

    def close_stop(self, stop):
        """STOP is over, with the stops that depend on it. Tells the client."""
        closed = [stop]
        if stop.live and stop in self.live:
            closed += [s for s in self.live[self.live.index(stop) + 1:]]
        grew = True
        while grew:                 # frame evals inside a closed stop
            grew = False
            for other in self.stops:
                if other not in closed and other.parent in closed:
                    closed.append(other)
                    grew = True
        for other in closed:
            if other in self.stops:
                self.stops.remove(other)
            if other in self.live:
                self.live.remove(other)
            if other is not stop and other.live:
                other.resume = ("abort",)
                other.act.reply_id = None
            if not other.live:
                other.frames = []
                other.exc = None
        self.send({"event": "closed", "stops": [s.sid for s in closed]})

    def find_stop(self, request):
        sid = request.get("stop")
        if sid is None:
            if not self.stops:
                raise _Fail("not-in-debugger", "no debugger stop")
            return self.stops[-1]
        for stop in self.stops:
            if stop.sid == sid:
                return stop
        raise _Fail("not-in-debugger", "that debugger stop is over")

    def find_frame(self, request):
        stop = self.find_stop(request)
        index = request.get("frame", 0)
        if not isinstance(index, int) or not 0 <= index < len(stop.frames):
            raise _Fail("remote", "no frame %r: the stop has %d frames" % (index, len(stop.frames)))
        frame, lineno = stop.frames[index]
        return stop, frame, lineno

    @staticmethod
    def frame_variables(frame):
        """[(name, value)]: a module-level frame hides its dunder names."""
        variables = dict(frame.f_locals)
        if frame.f_locals is frame.f_globals or frame.f_code.co_name == "<module>":
            variables = {k: v for k, v in variables.items() if not k.startswith("__")}
        return list(variables.items())

    def op_backtrace(self, request):
        stop = self.find_stop(request)
        return self.frame_list(stop, request.get("start") or 0, request.get("end"))

    def op_frame_locals(self, request):
        _, frame, _ = self.find_frame(request)
        return [{"name": name, "id": i, "value": short(value)}
                for i, (name, value) in enumerate(self.frame_variables(frame))]

    def op_frame_source(self, request):
        _, frame, lineno = self.find_frame(request)
        code = frame.f_code
        return {"file": code.co_filename, "line": lineno, "function": code_name(code),
                "snippet": linecache.getline(code.co_filename, lineno, frame.f_globals).rstrip("\n")}

    def op_frame_eval(self, request):
        stop, frame, _ = self.find_frame(request)
        code = request.get("code", "")
        filename = self.remember_source(code, "frame-eval")

        def thunk():
            local = dict(frame.f_locals)
            before = dict(local)
            try:
                value = self.execute(code, frame.f_globals, filename, local, top_await=False)
            finally:
                for name, new in local.items():     # assignments reach the frame
                    if name not in before or before[name] is not new:
                        try:
                            frame.f_locals[name] = new
                        except (TypeError, ValueError, KeyError):
                            pass
            return "value", value

        self.run(Activation(request.get("id"), thunk, parent=stop))
        return NOREPLY

    def op_restart(self, request):
        stop = self.find_stop(request)
        index = request.get("index")
        if not isinstance(index, int) or not 0 <= index < len(stop.restarts):
            raise _Fail("invalid-restart", "no restart %r" % index, index=index, count=len(stop.restarts))
        name = stop.restarts[index][0]
        act, text = stop.act, stop.text
        self.close_stop(stop)
        if stop.live:
            act.reply_id = request.get("id")
            stop.resume = ("abort",) if name == "ABORT" else ("continue",)
        elif name == "ABORT":
            self.reply(request.get("id"), {"result": {"aborted": True, "reason": text, "output": ""}})
        else:
            self.run(Activation(request.get("id"), act.thunk, parent=act.parent))
        return NOREPLY

    def op_step(self, request):
        stop, frame, _ = self.find_frame(request)
        if not stop.live:
            raise _Fail("remote", "this stop is post-mortem, its frames have finished: "
                                  "stepping needs a breakpoint() stop")
        mode = request.get("mode") or "into"
        if mode not in ("into", "next", "out"):
            raise _Fail("remote", "unknown step mode %r" % mode)
        self.close_stop(stop)
        stop.act.reply_id = request.get("id")
        stop.resume = ("step", mode, frame)
        return NOREPLY

    def on_breakpoint(self, *args, **kwargs):
        """breakpoint() in session code: a live stop."""
        if threading.current_thread() is self.main and self.acts:
            self.live_stop(sys._getframe(1), "break")

    def live_stop(self, frame, kind):
        """Stop the run in progress at FRAME and serve requests until resumed."""
        act = self.acts[-1]
        was_user, self.in_user = self.in_user, 0
        profile = sys.getprofile()
        sys.setprofile(None)
        sys.settrace(None)
        self.step = None
        frames = []
        walk = frame
        while walk is not None and user_frame_p(walk):
            frames.append((walk, walk.f_lineno))
            walk = walk.f_back
        where = frame_text(frame, frame.f_lineno)
        stop = Stop(kind, ("breakpoint at " if kind == "break" else "step: ") + where,
                    "Breakpoint" if kind == "break" else "Step", frames, act, live=True)
        self.push_stop(stop)
        self.drain_fds()
        self.reply(act.reply_id, {"debug": self.describe(stop), "output": act.take_output()})
        act.reply_id = None         # until a restart or step claims the run
        try:
            self.serve(stop)
        finally:
            self.in_user = was_user
        stop.frames = []
        sys.setprofile(profile)
        action = stop.resume
        if action[0] == "abort":
            raise _Abort()
        if action[0] == "step":
            self.start_step(action[1], action[2], [f for f, _ in frames])

    def start_step(self, mode, target, chain):
        if mode == "out":
            target = target.f_back
            if target is None or not user_frame_p(target):
                return              # nothing to stop in: the run goes on
            mode = "next"
        self.step = [mode, target]
        for frame in chain:
            frame.f_trace = self.tracer
        sys.settrace(self.tracer)

    def tracer(self, frame, event, arg):
        step = self.step
        if step is None or self.muted or not user_frame_p(frame):
            return None
        if event == "call":
            return self.tracer if step[0] == "into" else None
        if event == "line":
            if step[0] == "into" or frame is step[1]:
                self.live_stop(frame, "step")
        elif event == "return" and frame is step[1]:
            back = frame.f_back
            if back is not None and user_frame_p(back):
                back.f_trace = self.tracer
                self.step = ["next", back]
            else:
                self.step = None    # the outermost frame returned
        return self.tracer

    def op__gone(self, request):
        """The client left (kept helper): every stop is over."""
        for stop in list(self.stops):
            if stop in self.stops:
                self.close_stop(stop)
                if stop.live:
                    stop.act.reply_id = None
                    stop.resume = ("abort",)
        return NOREPLY

    # --- inspector --------------------------------------------------------

    def view(self, obj):
        parts, values = [], []

        def text(string):
            parts.append({"kind": "text", "text": string})

        def value(item):
            values.append(item)
            parts.append({"kind": "value", "text": short(item), "index": len(values) - 1})

        text("Type: ")
        value(type(obj))
        text("\n")
        if isinstance(obj, dict):
            text("Items (%d):\n" % len(obj))
            for key, item in itertools.islice(obj.items(), PART_CAP):
                text("  ")
                value(key)
                text(": ")
                value(item)
                text("\n")
            if len(obj) > PART_CAP:
                text("  ... %d more\n" % (len(obj) - PART_CAP))
        elif isinstance(obj, (list, tuple, set, frozenset, collections.deque)):
            text("Elements (%d):\n" % len(obj))
            for i, item in enumerate(itertools.islice(obj, PART_CAP)):
                text("  %d: " % i)
                value(item)
                text("\n")
            if len(obj) > PART_CAP:
                text("  ... %d more\n" % (len(obj) - PART_CAP))
        elif isinstance(obj, (str, bytes, bytearray)):
            text("Length: %d\n" % len(obj))
        try:
            names = [name for name in dir(obj) if not name.startswith("__")]
        except Exception:
            names = []
        hidden = (types.BuiltinFunctionType, types.MethodWrapperType,
                  types.MethodDescriptorType, types.WrapperDescriptorType)
        shown = 0
        for name in names:
            try:
                item = getattr(obj, name)
            except Exception as exc:
                item = exc
            if isinstance(item, hidden):
                continue
            if shown == 0:
                text("Attributes:\n")
            if shown == PART_CAP:
                text("  ...\n")
                break
            shown += 1
            text("  %s = " % name)
            value(item)
            text("\n")
        self.parts = values
        return {"title": "%s: %s" % (type_name(type(obj)), short(obj)),
                "id": self.position, "parts": parts}

    def inspect(self, obj):
        del self.history[self.position + 1:]
        self.history.append(obj)
        del self.history[:-50]
        self.position = len(self.history) - 1
        return self.view(obj)

    def op_inspect(self, request):
        code = request.get("code", "")
        context = request.get("context")
        filename = self.remember_source(code, "inspect")
        return self.inspect(self.execute(code, self.namespace(context), filename, top_await=False))

    def op_inspect_result(self, request):
        rid = request.get("result")
        if rid not in self.results:
            raise _Fail("remote", "that result is no longer kept")
        if request.get("index"):
            raise _Fail("remote", "a Python result has one value")
        return self.inspect(self.results[rid])

    def op_inspect_part(self, request):
        index = request.get("index")
        if not isinstance(index, int) or not 0 <= index < len(self.parts):
            raise _Fail("remote", "no inspector part %r" % index)
        return self.inspect(self.parts[index])

    def op_inspector_pop(self, request):
        if self.position <= 0:
            return None
        self.position -= 1
        return self.view(self.history[self.position])

    def op_inspector_next(self, request):
        if self.position >= len(self.history) - 1:
            return None
        self.position += 1
        return self.view(self.history[self.position])

    def op_inspect_frame_var(self, request):
        _, frame, _ = self.find_frame(request)
        variables = self.frame_variables(frame)
        var = request.get("var")
        if isinstance(var, int) and 0 <= var < len(variables):
            return self.inspect(variables[var][1])
        for name, value in variables:
            if name == var:
                return self.inspect(value)
        raise _Fail("remote", "no variable %r in that frame" % (var,))

    def op_inspect_condition(self, request):
        stop = self.find_stop(request)
        if stop.exc is not None:
            return self.inspect(stop.exc)
        if stop.frames:
            return self.inspect(stop.frames[0][0])
        raise _Fail("remote", "nothing to inspect at this stop")

    # --- look-up ----------------------------------------------------------

    def resolve(self, name, context):
        """→ (object, owner, attribute) for dotted NAME in CONTEXT's namespace,
        the builtins, or the loaded modules. CONTEXT must be loaded already."""
        namespace = self.loaded_namespace(context)
        parts = name.strip().split(".")
        if not all(part.isidentifier() for part in parts):
            raise _Fail("remote", "not a dotted name: %r" % name)
        head = parts[0]
        if head in namespace:
            obj, rest, owner = namespace[head], parts[1:], namespace
        elif hasattr(builtins, head):
            obj, rest, owner = getattr(builtins, head), parts[1:], builtins
        else:
            for count in range(len(parts), 0, -1):
                module = sys.modules.get(".".join(parts[:count]))
                if module is not None:
                    obj, rest, owner = module, parts[count:], None
                    break
            else:
                raise _Fail("remote", "name %r is not defined in %s" % (head, context or "__main__"))
        for attribute in rest:
            owner = obj
            obj = getattr(obj, attribute)
        return obj, owner, parts[-1]

    @staticmethod
    def signature(obj):
        try:
            return str(inspect.signature(obj))
        except (ValueError, TypeError):
            return None

    @staticmethod
    def kind(obj):
        if inspect.ismodule(obj):
            return "module"
        if inspect.isclass(obj):
            return "class"
        if inspect.iscoroutinefunction(obj):
            return "coroutine function"
        if inspect.isgeneratorfunction(obj):
            return "generator function"
        if inspect.isbuiltin(obj):
            return "built-in function"
        if inspect.ismethod(obj):
            return "method"
        if inspect.isfunction(obj):
            return "function"
        if callable(obj):
            return "callable %s" % type_name(type(obj))
        return "instance of %s" % type_name(type(obj))

    def location(self, obj):
        """→ (file, line) of OBJ's definition, or None."""
        if isinstance(obj, property):
            obj = obj.fget
        try:
            obj = inspect.unwrap(obj)
        except ValueError:
            pass
        if not (inspect.ismodule(obj) or inspect.isclass(obj) or inspect.isroutine(obj)
                or inspect.iscode(obj) or inspect.isframe(obj)):
            obj = type(obj)
        try:
            filename = inspect.getsourcefile(obj) or inspect.getfile(obj)
        except (TypeError, OSError):
            return None
        try:
            line = 1 if inspect.ismodule(obj) else inspect.getsourcelines(obj)[1]
        except (TypeError, OSError):
            code = getattr(obj, "__code__", None)
            line = code.co_firstlineno if code is not None else 1
        return filename, max(1, line)

    def op_describe(self, request):
        name = request["name"]
        obj, _, _ = self.resolve(name, request.get("context"))
        lines = ["%s: %s" % (name, self.kind(obj))]
        signature = self.signature(obj) if callable(obj) else None
        if signature:
            lines.append("  %s%s" % (name.split(".")[-1], signature))
        doc = inspect.getdoc(obj) if (callable(obj) or inspect.ismodule(obj)) else None
        if doc:
            lines.append("  %s" % doc.strip().splitlines()[0])
        lines.append("  value: %s" % short(obj))
        where = self.location(obj) if (callable(obj) or inspect.ismodule(obj)) else None
        if where:
            lines.append("  defined at %s:%d" % where)
        return "\n".join(lines)

    def op_documentation(self, request):
        obj, _, _ = self.resolve(request["name"], request.get("context"))
        return inspect.getdoc(obj)

    def op_arglist(self, request):
        obj, _, _ = self.resolve(request["name"], request.get("context"))
        signature = self.signature(obj)
        if signature is None:       # some builtins: the doc's first line has it
            doc = (getattr(obj, "__doc__", None) or "").strip().splitlines()
            if doc and "(" in doc[0]:
                signature = doc[0][doc[0].index("("):]
        return signature

    def op_completions(self, request):
        completer = rlcompleter.Completer(self.loaded_namespace(request.get("context")))
        found = []
        for state in range(1000):
            try:
                match = completer.complete(request.get("prefix", ""), state)
            except Exception:
                break
            if match is None:
                break
            match = match.rstrip()  # rlcompleter decorates callables and keywords
            for tail in ("()", "(", ":"):
                if match.endswith(tail):
                    match = match[:-len(tail)]
            if match and match not in found:
                found.append(match)
        return found

    def op_apropos(self, request):
        pattern = request.get("pattern", "").lower()
        public = bool(request.get("external_only"))
        found = []

        def scan(prefix, names):
            for name in names:
                if (isinstance(name, str) and pattern in name.lower()
                        and not (public and name.startswith("_"))):
                    found.append(prefix + name)

        scan("", list(self.loaded_namespace(request.get("context"))))
        scan("", dir(builtins))
        for module_name, module in sorted(list(sys.modules.items())):
            names = getattr(module, "__dict__", None)
            if module is self.namespace_main or module_name == "repl_server" or names is None:
                continue
            if public and any(part.startswith("_") for part in module_name.split(".")):
                continue
            scan(module_name + ".", list(names))
        unique = list(dict.fromkeys(found))
        return unique[:1000]

    def op_find_definitions(self, request):
        name = request["name"]
        obj, _, _ = self.resolve(name, request.get("context"))
        where = self.location(obj)
        if where is None:
            return []
        filename, line = where
        return [{"name": "%s %s" % (self.kind(obj), name), "file": filename, "line": line,
                 "snippet": linecache.getline(filename, line).rstrip("\n")}]

    def op_threads(self, request):
        return [{"index": i, "id": thread.ident, "name": thread.name,
                 "status": "main" if thread is self.main
                 else ("daemon" if thread.daemon else "running")}
                for i, thread in enumerate(threading.enumerate())]

    # --- trace ------------------------------------------------------------

    def trace_event(self, depth, text):
        self.send({"event": "trace", "text": "%s%d: %s" % ("  " * min(depth, 40), depth, text)})

    def trace_call(self, depth, name, args, kwargs):
        self.muted += 1             # reprs run code: keep them out of traces and steps
        try:
            arguments = [short(a) for a in args] + ["%s=%s" % (k, short(v)) for k, v in kwargs.items()]
            self.trace_event(depth, "%s(%s)" % (name, ", ".join(arguments)))
        finally:
            self.muted -= 1

    def trace_outcome(self, depth, name, verb, value):
        self.muted += 1
        try:
            self.trace_event(depth, "%s %s %s" % (name, verb, short(value)))
        finally:
            self.muted -= 1

    def traced_names(self):
        return [name for _, name in self.traced] + (["*"] if self.trace_all else [])

    def make_wrapper(self, name, function):
        server = self

        @functools.wraps(function)
        def traced(*args, **kwargs):
            # the helper's own calls (it uses json, os, ...) are not the session's
            if server.muted or sys._getframe(1).f_code.co_filename == HERE:
                return function(*args, **kwargs)
            depth = server.trace_depth
            server.trace_depth = depth + 1
            server.trace_call(depth, name, args, kwargs)
            try:
                value = function(*args, **kwargs)
            except BaseException as exc:
                server.trace_outcome(depth, name, "raised", exc)
                raise
            else:
                server.trace_outcome(depth, name, "returned", value)
                return value
            finally:
                server.trace_depth = depth

        return traced

    def op_trace(self, request):
        spec = request["spec"]
        context = request.get("context") or "__main__"
        if spec == ":all":
            self.trace_all = True
            return self.traced_names()
        if (context, spec) in self.traced:
            self.untrace((context, spec))
        obj, owner, attribute = self.resolve(spec, context)
        if owner is None or inspect.isclass(obj) or not callable(obj):
            raise _Fail("remote", "%s is not a function" % spec)
        if isinstance(owner, dict):
            raw = owner[attribute]
        elif inspect.isclass(owner) or inspect.ismodule(owner):
            raw = inspect.getattr_static(owner, attribute)
        else:
            raw = obj               # an instance: wrap its bound method
        if isinstance(raw, (staticmethod, classmethod)):
            new = type(raw)(self.make_wrapper(spec, raw.__func__))
        else:
            new = self.make_wrapper(spec, raw)
        self.assign(owner, attribute, new)
        self.traced[(context, spec)] = (owner, attribute, raw, new)
        return self.traced_names()

    @staticmethod
    def assign(owner, attribute, value):
        if isinstance(owner, dict):
            owner[attribute] = value
        else:
            setattr(owner, attribute, value)

    def untrace(self, key):
        owner, attribute, raw, new = self.traced.pop(key)
        if isinstance(owner, dict):
            current = owner.get(attribute)
        else:
            try:
                current = inspect.getattr_static(owner, attribute)
            except AttributeError:
                current = None
        if current is new:          # not redefined meanwhile
            self.assign(owner, attribute, raw)

    def op_untrace(self, request):
        spec = request["spec"]
        context = request.get("context") or "__main__"
        if spec == ":all":
            self.trace_all = False
            for key in list(self.traced):
                self.untrace(key)
        elif (context, spec) in self.traced:
            self.untrace((context, spec))
        return self.traced_names()

    def profiler(self, frame, event, arg):
        """sys.setprofile hook of trace :all: every Python-level call of a run."""
        if self.profiling or self.muted or event not in ("call", "return"):
            return
        code = frame.f_code
        if code.co_filename == HERE or code.co_filename.startswith("<frozen") \
                or code.co_name == "<module>":
            return
        self.profiling = True
        try:
            name = code_name(code)
            module = frame.f_globals.get("__name__")
            if module and module != "__main__":
                name = "%s.%s" % (module, name)
            if event == "call":
                info = inspect.getargvalues(frame)
                arguments = ["%s=%s" % (a, short(info.locals.get(a))) for a in info.args]
                if info.varargs:
                    arguments.append("*%s=%s" % (info.varargs, short(info.locals.get(info.varargs))))
                if info.keywords:
                    arguments.append("**%s=%s" % (info.keywords, short(info.locals.get(info.keywords))))
                self.trace_event(self.trace_depth, "%s(%s)" % (name, ", ".join(arguments)))
                self.trace_depth += 1
            else:
                self.trace_depth = max(0, self.trace_depth - 1)
                self.trace_event(self.trace_depth, "%s returned %s" % (name, short(arg)))
        except Exception:
            pass
        finally:
            self.profiling = False


def write_port_file(path, port, token):
    """Atomic, private: the token lets a client run code here."""
    temporary = "%s.%d.tmp" % (path, os.getpid())
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as out:
        out.write("%d %s\n" % (port, token))
    os.replace(temporary, path)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Python session helper of repl-backend-python")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--port-file", help="write 'PORT TOKEN' here once listening")
    parser.add_argument("--token", default=os.environ.get("REPL_SERVER_TOKEN"),
                        help="shared secret a client must send (default: a random one)")
    parser.add_argument("--keep", action="store_true",
                        help="keep the session when the client leaves and wait for the next one")
    parser.add_argument("--no-capture-fds", action="store_true",
                        help="leave fd 1 and 2 alone (only sys.stdout / sys.stderr are captured)")
    args = parser.parse_args(argv)
    token = args.token or secrets.token_hex(16)
    listener = socket.create_server((args.host, args.port))
    port = listener.getsockname()[1]
    log = os.fdopen(os.dup(2), "w", buffering=1, errors="replace")
    faulthandler.enable(log)
    if args.port_file:
        write_port_file(args.port_file, port, token)
    else:
        log.write("repl-server listening on %s:%d token %s\n" % (args.host, port, token))
    server = Server(listener, token, keep=args.keep, log=log)
    server.install(capture_fds=not args.no_capture_fds)
    server.start()


if __name__ == "__main__":
    main()
