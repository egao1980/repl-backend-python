(in-package #:repl-backend-python/tests)

;;; The package uses REPL-PROTOCOL, so a DEFUN under one of its exported names
;;; replaces the protocol's function for every backend in the image.
(deftest protocol-functions-left-alone
  (let ((own (asdf:system-source-directory "repl-backend-python")))
    (do-external-symbols (symbol '#:repl-protocol)
      (when (and (fboundp symbol)
                 (not (typep (fdefinition symbol) 'generic-function))
                 (not (macro-function symbol)))
        (let ((file #+sbcl (let ((source (sb-introspect:find-definition-source (fdefinition symbol))))
                             (sb-introspect:definition-source-pathname source))
                    #-sbcl nil))
          (when file
            (ng (uiop:subpathp (translate-logical-pathname file) own)
                (format nil "~(~A~) is not defined here" symbol))))))))

;;; What the shared conformance suite does not cover.

;;; Start-up reads few stdlib files: on a cold or busy disk (Windows CI) each
;;; costs a read and the spawn waits for the port file (issue #10).
(deftest lean-start-up
  (with-session (conn)
    (testing "heavy modules are not imported before they are needed"
      (ok (equal (value (repl-eval conn (lines "import sys"
                                               "[m for m in ('argparse', 'asyncio', 'platform', 'secrets', 'hmac', 'shutil', 'tempfile') if m in sys.modules]")))
                 "[]")))
    (testing "top-level await imports asyncio itself"
      (ok (equal (value (repl-eval conn (lines "async def lean_f():" "    return 'done'" "await lean_f()")))
                 "'done'")))
    (testing "the session reports its interpreter without platform"
      (let ((info (repl-connection-info conn)))
        (ok (equal (value (repl-eval conn "import platform; platform.python_version()"))
                   (format nil "'~A'" (connection-info-version info))))
        (ok (equal (value (repl-eval conn "platform.python_implementation()"))
                   (format nil "'~A'" (connection-info-implementation info))))))))

(deftest eval-values
  (with-session (conn)
    (testing "the value of a trailing expression is the one value"
      (ok (equal (eval-result-values (repl-eval conn (lines "a = 20" "b = 22" "a + b"))) '("42")))
      (ok (equal (eval-result-values (repl-eval conn "'text'")) '("'text'"))))
    (testing "statements and None give no values"
      (ok (null (eval-result-values (repl-eval conn "c = 1"))))
      (ok (null (eval-result-values (repl-eval conn "None"))))
      (ok (null (eval-result-values (repl-eval conn "")))))
    (testing "_ is the last value, as in the interactive interpreter"
      (repl-eval conn "6 * 7")
      (ok (equal (value (repl-eval conn "_")) "42")))
    (testing "code that does not parse is an aborted result"
      (let ((r (repl-eval conn "def (")))
        (ok (typep r 'eval-result))
        (ok (eval-result-aborted-p r))
        (ok (search "SyntaxError" (eval-result-reason r)))
        (ok (null (repl-debugger-state conn)))))
    (testing "top-level await"
      (ok (equal (value (repl-eval conn (lines "import asyncio" "await asyncio.sleep(0, 'done')")))
                 "'done'")))
    (testing "exit() does not end the session"
      (let ((state (repl-eval conn "exit()")))
        (ok (typep state 'debugger-state))
        (ok (equal (debugger-state-condition-type state) "SystemExit"))
        (leave-debugger conn)
        (ok (equal (value (repl-eval conn "1 + 1")) "2"))))))

(deftest contexts
  (with-session (conn)
    (testing "a context is a module: definitions stay apart"
      (repl-eval conn "import json")
      (repl-eval conn "context_marker = 'in json'" :context "json")
      (ok (equal (value (repl-eval conn "context_marker" :context "json")) "'in json'"))
      (ok (equal (value (repl-eval conn "json.context_marker")) "'in json'"))
      (ok (typep (repl-eval conn "context_marker") 'debugger-state) "not in __main__")
      (leave-debugger conn))
    (testing ":package is the same argument"
      (ok (equal (value (repl-eval conn "__name__" :package "json")) "'json'")))
    (testing "a module that is not loaded yet is imported"
      (ok (equal (value (repl-eval conn "__name__" :context "colorsys")) "'colorsys'")))
    (testing "a module that does not exist is an aborted result"
      (let ((r (repl-eval conn "1" :context "no_such_module_here")))
        (ok (typep r 'eval-result))
        (ok (eval-result-aborted-p r))
        (ok (search "ModuleNotFoundError" (eval-result-reason r)))))
    (testing "connection info"
      (let ((info (repl-connection-info conn)))
        (ok (eq (connection-info-language info) :python))
        (ok (equal (connection-info-context info) "__main__"))
        (ok (stringp (connection-info-implementation info)))
        (ok (stringp (connection-info-version info)))
        (ok (integerp (connection-info-pid info)))
        (ok (plusp (length (connection-info-features info))))))))

(deftest output
  (with-session (conn)
    (testing "stdout and stderr of an evaluation, in order"
      (let ((r (repl-eval conn (lines "import sys" "print('one')"
                                      "print('two', file=sys.stderr)" "print('three')"))))
        (ok (equal (eval-result-output r) (lines "one" "two" "three" "")))))
    (testing "bytes written to fd 1 by a child process"
      (let ((r (repl-eval conn (lines "import subprocess, sys" "print('before')"
                                      ;; bytes, so a Windows child does not write CRLF
                                      "subprocess.run([sys.executable, '-c', 'import sys; sys.stdout.buffer.write(b\"child\\\\n\")'])"
                                      "print('after')"))))
        (ok (equal (eval-result-output r) (lines "before" "child" "after" "")))))
    (testing "unicode in values and output"
      (let ((r (repl-eval conn (lines "s = 'héllo ✓ 日本語 😀'" "print(s)" "s"))))
        (ok (equal (eval-result-output r) (lines "héllo ✓ 日本語 😀" "")))
        (ok (equal (value r) "'héllo ✓ 日本語 😀'"))))
    (testing "large output"
      (let ((r (repl-eval conn "print('x' * 2000000)")))
        (ok (= (length (eval-result-output r)) 2000001))))
    (testing "a large value"
      (ok (= (length (value (repl-eval conn "'y' * 1000000"))) 1000002)))
    (testing "output from a background thread between evaluations"
      (let ((heard '()))
        (repl-output conn :clear t)
        (setf (repl-event-listener conn)
              (lambda (kind data) (when (eq kind :output) (push data heard))))
        (repl-eval conn (lines "import threading, time"
                               "def conformance_bg():"
                               "    time.sleep(0.2)"
                               "    print('from the background')"
                               "threading.Thread(target=conformance_bg).start()"))
        (ok (wait-until (lambda ()
                          (search (lines "from the background" "") (repl-output conn)))))
        (ok (search "from the background" (format nil "~{~A~}" heard)) "the listener heard it")
        (setf (repl-event-listener conn) nil)
        (ok (equal (repl-output conn :clear t) (lines "from the background" "")))
        (ok (equal (repl-output conn) ""))))
    (testing "input() does not hang"
      (ok (typep (repl-eval conn "input()" :timeout 10) 'debugger-state))
      (leave-debugger conn))))

(deftest debugger
  (with-session (conn)
    (repl-eval conn (lines "def inner(a, b):" "    total = a + b" "    return total / 0"
                           "def outer(n):" "    return inner(n, 1)"))
    (testing "an error is a stop with frames, innermost first"
      (let ((state (repl-eval conn (lines "print('before the error')" "outer(41)"))))
        (ok (typep state 'python-debugger-state))
        (ok (eq (debugger-state-kind state) :error))
        (ok (equal (debugger-state-condition state) "ZeroDivisionError: division by zero"))
        (ok (equal (debugger-state-condition-type state) "ZeroDivisionError"))
        (ok (= (debugger-state-level state) 1))
        (ok (equal (debugger-state-thread state) "MainThread"))
        (ok (equal (mapcar #'restart-info-name (debugger-state-restarts state)) '("ABORT" "RETRY")))
        (let ((frames (repl-backtrace conn)))
          (ok (= (length frames) 3))
          (ok (search "inner" (frame-info-description (first frames))))
          (ok (search "return total / 0" (frame-info-description (first frames))))
          (ok (search "outer" (frame-info-description (second frames))))
          (ok (equal (mapcar #'frame-info-index frames) '(0 1 2))))
        (ok (= (length (repl-backtrace conn :start 1 :end 2)) 1))
        (ok (search "before the error" (repl-output conn)) "output before the stop is kept")))
    (testing "frame locals"
      (let ((locals (repl-frame-locals conn 0)))
        (ok (equal (mapcar #'frame-local-name locals) '("a" "b" "total")))
        (ok (equal (mapcar #'frame-local-value locals) '("41" "1" "42"))))
      (ok (equal (mapcar #'frame-local-name (repl-frame-locals conn 1)) '("n"))))
    (testing "frame source"
      (let ((location (repl-frame-source conn 0)))
        (ok (= (source-location-line location) 3))
        (ok (equal (source-location-snippet location) "    return total / 0"))
        (ok (stringp (source-location-file location)))))
    (testing "eval in a frame sees its locals"
      (ok (equal (repl-eval-in-frame conn 0 "total * 2") "84"))
      (ok (equal (repl-eval-in-frame conn 1 "n") "41"))
      (ok (equal (repl-eval-in-frame conn 0 "x = 1") "None")))
    (testing "inspect a frame variable and the exception"
      (ok (search "int: 42" (inspector-view-title (repl-inspect-frame-var conn 0 "total"))))
      (ok (search "int: 41" (inspector-view-title (repl-inspect-frame-var conn 0 0))))
      (ok (search "ZeroDivisionError" (inspector-view-title (repl-inspect-condition conn)))))
    (testing "nested debugger levels"
      (let* ((outer (repl-debugger-state conn))
             (inner (repl-eval-in-frame conn 0 "undefined_name_here")))
        (ok (typep inner 'debugger-state))
        (ok (search "undefined_name_here" (debugger-state-condition inner)))
        (ok (> (debugger-state-level inner) (debugger-state-level outer)))
        (ok (eq inner (repl-debugger-state conn)))
        (testing "aborting the inner level returns to the outer one"
          (let ((r (repl-invoke-restart conn (restart-named inner "ABORT"))))
            (ok (eval-result-aborted-p r))
            (ok (eq (repl-debugger-state conn) outer))))
        (testing "aborting the outer level closes the levels inside it"
          (repl-eval-in-frame conn 0 "undefined_name_here")
          (ok (eval-result-aborted-p
               (repl-invoke-restart conn (restart-named outer "ABORT")
                                    :level (debugger-state-level outer))))
          (ok (null (repl-debugger-state conn))))))
    (testing "outside a stop the debugger operations refuse"
      (ok (signals (repl-backtrace conn) 'repl-not-in-debugger))
      (ok (signals (repl-frame-locals conn 0) 'repl-not-in-debugger))
      (ok (signals (repl-invoke-restart conn 0) 'repl-not-in-debugger)))
    (testing "a frame that is not there"
      (repl-eval conn "outer(1)")
      (ok (signals (repl-frame-locals conn 99) 'repl-remote-error))
      (ok (signals (repl-step conn 0) 'repl-remote-error) "a post-mortem stop cannot be stepped")
      (leave-debugger conn))
    (testing "the listener sees stops open and close"
      (let ((seen '()))
        (setf (repl-event-listener conn)
              (lambda (kind data) (declare (ignore data)) (push kind seen)))
        (repl-eval conn "outer(2)")
        (leave-debugger conn)
        (setf (repl-event-listener conn) nil)
        (ok (member :debug seen))
        (ok (member :debug-return seen))))))

(deftest fix-and-retry
  (with-session (conn)
    (ok (compile-result-success-p
         (repl-compile-string conn (lines "def ratio(a, b):" "    return a / b"))))
    (let ((state (repl-eval conn (lines "attempts = globals().get('attempts', 0) + 1"
                                        "ratio(1, 0) + 1"))))
      (ok (typep state 'debugger-state))
      (ok (search "ratio" (frame-info-description (first (debugger-state-frames state)))))
      (testing "retry without a fix stops again"
        (let ((again (repl-invoke-restart conn (restart-named state "RETRY"))))
          (ok (typep again 'debugger-state))
          (ok (not (eq again state)))
          (ok (eq again (repl-debugger-state conn)))
          (setf state again)))
      (testing "fix the function while stopped, then retry"
        (ok (compile-result-success-p
             (repl-compile-string conn (lines "def ratio(a, b):" "    return a / b if b else 0"))))
        (let ((r (repl-invoke-restart conn (restart-named state "RETRY"))))
          (ok (typep r 'eval-result))
          (ok (equal (eval-result-values r) '("1")))
          (ok (null (repl-debugger-state conn)))))
      (ok (equal (value (repl-eval conn "attempts")) "3") "the code ran three times"))))

(deftest stepping
  (with-session (conn)
    (repl-eval conn (lines "def double(x):" "    y = x + x" "    return y"
                           "def run(n):" "    a = double(n)" "    b = double(a)" "    return b"))
    (testing "breakpoint() is a live stop"
      (let ((state (repl-eval conn (lines "breakpoint()" "r = run(1)" "r"))))
        (ok (typep state 'python-debugger-state))
        (ok (eq (debugger-state-kind state) :break))
        (ok (equal (mapcar #'restart-info-name (debugger-state-restarts state))
                   '("ABORT" "CONTINUE")))
        (testing ":into goes to the next line, into calls"
          (let ((s (repl-step conn 0 :mode :into)))
            (ok (eq (debugger-state-kind s) :step))
            (ok (search "r = run(1)" (debugger-state-condition s))))
          (let ((s (repl-step conn 0 :mode :into)))
            (ok (search "a = double(n)" (debugger-state-condition s)))
            (ok (= (length (debugger-state-frames s)) 2))))
        (testing ":next stays in the frame"
          (let ((s (repl-step conn 0 :mode :next)))
            (ok (search "b = double(a)" (debugger-state-condition s)))
            (ok (equal (repl-eval-in-frame conn 0 "a") "2") "live locals")))
        (testing "an assignment in a live frame changes the run"
          ;; frame.f_locals writes through since Python 3.13 (PEP 667)
          (when (python-at-least-p conn 3 13)
            (repl-eval-in-frame conn 0 "a = 10")
            (ok (equal (repl-eval-in-frame conn 0 "a") "10"))))
        (testing ":into enters the callee, :out leaves it"
          (let ((s (repl-step conn 0 :mode :into)))
            (ok (search "y = x + x" (debugger-state-condition s))))
          (let ((s (repl-step conn 0 :mode :out)))
            (ok (search "return b" (debugger-state-condition s)))))
        (testing "stepping out of the outermost frame finishes the evaluation"
          (let ((s (repl-step conn 0 :mode :out)))
            (ok (search "r" (debugger-state-condition s)))
            (let ((r (repl-step conn 0 :mode :out)))
              (ok (typep r 'eval-result))
              (ok (equal (value r) (if (python-at-least-p conn 3 13) "20" "4")))
              (ok (null (repl-debugger-state conn))))))))
    (testing "CONTINUE goes on, ABORT gives up"
      (let ((state (repl-eval conn (lines "print('started')" "breakpoint()" "run(2)"))))
        (ok (equal (value (repl-invoke-restart conn (restart-named state "CONTINUE"))) "8")))
      (let* ((state (repl-eval conn (lines "breakpoint()" "run(2)")))
             (r (repl-invoke-restart conn (restart-named state "ABORT"))))
        (ok (eval-result-aborted-p r))
        (ok (null (repl-debugger-state conn)))))
    (testing "an evaluation while stopped, then an error while stepping"
      (let ((state (repl-eval conn (lines "breakpoint()" "run('a') / 2"))))
        (ok (equal (value (repl-eval conn "1 + 1")) "2") "the session still evaluates")
        (ok (eq (repl-debugger-state conn) state))
        (let ((s (repl-step conn 0 :mode :out)))
          (ok (typep s 'python-debugger-state))
          (ok (eq (debugger-state-kind s) :error))
          (ok (search "TypeError" (debugger-state-condition s))))
        (leave-debugger conn)))))

(deftest interrupt-and-timeout
  (with-session (conn)
    (testing "interrupt breaks a sleep and stops with frames"
      (let* ((result nil)
             (worker (bt2:make-thread
                      (lambda ()
                        (setf result (repl-eval conn (lines "import time" "time.sleep(60)")
                                                :timeout 30))))))
        (sleep 0.5)
        (repl-interrupt conn)
        (bt2:join-thread worker)
        (ok (typep result 'debugger-state))
        (ok (equal (debugger-state-condition-type result) "KeyboardInterrupt"))
        (ok (search "time.sleep(60)" (frame-info-description (first (repl-backtrace conn)))))
        (leave-debugger conn)))
    (testing "interrupt with nothing running is harmless"
      (repl-interrupt conn)
      (ok (equal (value (repl-eval conn "1 + 1")) "2")))
    (testing "the timeout's INTERRUPT restart stops the evaluation"
      (let ((result (handler-bind ((repl-timeout (lambda (c)
                                                   (declare (ignore c))
                                                   (invoke-restart 'interrupt))))
                      (repl-eval conn (lines "import time" "time.sleep(60)") :timeout 0.3))))
        (ok (typep result 'debugger-state))
        (leave-debugger conn)))
    (testing "the timeout's KEEP-WAITING restart waits for the reply"
      (let* ((timeouts 0)
             (result (handler-bind ((repl-timeout (lambda (c)
                                                    (declare (ignore c))
                                                    (incf timeouts)
                                                    (invoke-restart 'keep-waiting))))
                       (repl-eval conn (lines "import time" "time.sleep(0.5)" "'slept'")
                                  :timeout 0.2))))
        (ok (plusp timeouts))
        (ok (equal (value result) "'slept'"))))
    (testing "a caller that unwinds abandons the request; its late stop is still known"
      (ok (signals (repl-eval conn (lines "import time" "time.sleep(0.4)" "1 / 0") :timeout 0.1)
              'repl-timeout))
      (ok (wait-until (lambda () (repl-debugger-state conn))))
      (leave-debugger conn)
      (ok (equal (value (repl-eval conn "2 + 2")) "4")))))

(deftest load-and-reload
  (with-session (conn)
    (with-temporary-directory (directory)
      (let ((path (merge-pathnames "reload_unit.py" directory)))
        (write-file path (lines "def answer():" "    return 1" ""))
        (testing "load a file by path: a module named after it"
          (let ((r (repl-load-system conn (uiop:native-namestring path))))
            (ok (typep r 'eval-result))
            (ok (not (eval-result-aborted-p r))))
          (ok (equal (value (repl-eval conn "reload_unit.answer()")) "1"))
          (ok (equal (value (repl-eval conn "reload_unit.__name__")) "'reload_unit'")))
        (testing "loading again picks up the changed file"
          ;; same size, same second: a stale .pyc would hide the change
          (write-file path (lines "def answer():" "    return 2" ""))
          (ok (typep (repl-load-system conn "reload_unit") 'eval-result))
          (ok (equal (value (repl-eval conn "reload_unit.answer()")) "2"))
          (write-file path (lines "def answer():" "    return 3" ""))
          (ok (typep (repl-load-system conn path) 'eval-result))
          (ok (equal (value (repl-eval conn "reload_unit.answer()")) "3")))
        (testing "find the definition in the file"
          (let ((found (repl-find-definitions conn "reload_unit.answer")))
            (ok (= (length found) 1))
            (ok (search "reload_unit.py"
                        (source-location-file (xref-entry-location (first found)))))
            (ok (= (source-location-line (xref-entry-location (first found))) 1))))
        (testing "a unit that fails while loading stops in the debugger"
          (write-file path (lines "def answer():" "    return 4" "broken = 1 / 0" ""))
          (let ((state (repl-load-system conn "reload_unit")))
            (ok (typep state 'debugger-state))
            (ok (search "ZeroDivisionError" (debugger-state-condition state)))
            (testing "fix the file and RETRY the load"
              (write-file path (lines "def answer():" "    return 5" ""))
              (ok (typep (repl-invoke-restart conn (restart-named state "RETRY")) 'eval-result))
              (ok (equal (value (repl-eval conn "reload_unit.answer()")) "5")))))
        (testing "a unit that does not exist is an aborted result"
          (let ((r (repl-load-system conn "no_such_unit_anywhere")))
            (ok (typep r 'eval-result))
            (ok (eval-result-aborted-p r))
            (ok (search "No module named" (eval-result-reason r)))))
        (testing "compile-file reports notes; with :load it loads"
          (let ((bad (merge-pathnames "bad_unit.py" directory))
                (good (merge-pathnames "good_unit.py" directory)))
            (write-file bad (lines "x = 1" "def broken(:" "    pass" ""))
            (write-file good (lines "def hello():" "    return 'from the file'" ""))
            (let ((r (repl-compile-file conn bad :load t)))
              (ok (typep r 'compile-result))
              (ok (not (compile-result-success-p r)))
              (ok (not (compile-result-loaded-p r)))
              (let ((note (first (compile-result-notes r))))
                (ok (eq (compiler-note-severity note) :error))
                (ok (search "SyntaxError" (compiler-note-message note)))
                (ok (= (source-location-line (compiler-note-location note)) 2))
                (ok (search "bad_unit.py" (source-location-file (compiler-note-location note))))))
            (let ((r (repl-compile-file conn good)))
              (ok (compile-result-success-p r))
              (ok (not (compile-result-loaded-p r))))
            (let ((r (repl-compile-file conn good :load t)))
              (ok (compile-result-success-p r))
              (ok (compile-result-loaded-p r))
              (ok (equal (value (repl-eval conn "good_unit.hello()")) "'from the file'")))))))))

(deftest compile-string
  (with-session (conn)
    (with-temporary-directory (directory)
      (let* ((path (merge-pathnames "source_file.py" directory))
             (definition (lines "def at_line_seven():" "    raise RuntimeError('located')"))
             (text (format nil "~A~A~%" (lines "# 1" "# 2" "# 3" "# 4" "# 5" "# 6" "") definition))
             (file (uiop:native-namestring path)))
        (write-file path text)
        (testing "a traceback points at the lines of the file"
          (ok (compile-result-success-p
               (repl-compile-string conn definition :filename file :line 7)))
          (let ((state (repl-eval conn "at_line_seven()")))
            (ok (typep state 'debugger-state))
            (let ((location (repl-frame-source conn 0)))
              (ok (equal (source-location-file location) file))
              (ok (= (source-location-line location) 8))
              (ok (equal (source-location-snippet location) "    raise RuntimeError('located')")))
            (leave-debugger conn)))
        (testing "the line comes from a character position too"
          (ok (compile-result-success-p
               (repl-compile-string conn (lines "def from_position():" "    return 1 / 0")
                                    :filename path :position (search "def" text))))
          (repl-eval conn "from_position()")
          (ok (= (source-location-line (repl-frame-source conn 0)) 8))
          (leave-debugger conn))
        (testing "find-definitions gives the file and line"
          (let ((location (xref-entry-location
                           (first (repl-find-definitions conn "at_line_seven")))))
            (ok (equal (source-location-file location) file))
            (ok (= (source-location-line location) 7))))
        (testing "a syntax error is a located note, in file lines"
          (let* ((r (repl-compile-string conn (lines "def ok_line():" "    return (" "")
                                         :filename file :line 7))
                 (note (first (compile-result-notes r))))
            (ok (not (compile-result-success-p r)))
            (ok (eq (compiler-note-severity note) :error))
            (ok (search "SyntaxError" (compiler-note-message note)))
            (ok (equal (source-location-file (compiler-note-location note)) file))
            (ok (= (source-location-line (compiler-note-location note)) 8))))))
    (testing "a warning is a note and the code is still defined"
      (let ((r (repl-compile-string conn (lines "def warned(x):" "    return x is 1"))))
        (ok (compile-result-success-p r))
        (ok (find :warning (compile-result-notes r) :key #'compiler-note-severity))
        (ok (equal (value (repl-eval conn "warned(2)")) "False"))))
    (testing "compile-string defines in the context module"
      (repl-compile-string conn (lines "def in_json():" "    return __name__") :context "json")
      (ok (equal (value (repl-eval conn "in_json()" :context "json")) "'json'")))
    (testing "an error while the definitions run stops in the debugger"
      (let ((state (repl-compile-string conn (lines "def fine():" "    return 1" "undefined_at_top"))))
        (ok (typep state 'debugger-state))
        (ok (search "NameError" (debugger-state-condition state)))
        (leave-debugger conn)))))

(deftest class-patched-in-place
  (with-session (conn)
    (repl-compile-string conn (lines "class Account:"
                                     "    rate = 1"
                                     "    def __init__(self, balance):"
                                     "        self.balance = balance"
                                     "    def total(self):"
                                     "        return self.balance"
                                     "    def gone(self):"
                                     "        return 'old'"
                                     "class Savings(Account):"
                                     "    def total(self):"
                                     "        return super().total() + 1"))
    (repl-eval conn (lines "account = Account(100)" "savings = Savings(100)" "kept = Account"))
    (ok (equal (value (repl-eval conn "(account.total(), savings.total())")) "(100, 101)"))
    (ok (compile-result-success-p
         (repl-compile-string conn (lines "class Account:"
                                          "    rate = 2"
                                          "    def __init__(self, balance):"
                                          "        self.balance = balance"
                                          "    def total(self):"
                                          "        return self.balance * self.rate"
                                          "    def describe(self):"
                                          "        return super().__repr__()[:1] + type(self).__name__"))))
    (testing "existing instances see the new methods"
      (ok (equal (value (repl-eval conn "account.total()")) "200"))
      (ok (equal (value (repl-eval conn "account.describe()")) "'<Account'")))
    (testing "the class object is the same one"
      (ok (equal (value (repl-eval conn "(Account is kept, type(account) is Account)"))
                 "(True, True)")))
    (testing "subclasses and their instances follow"
      (ok (equal (value (repl-eval conn "savings.total()")) "201"))
      (ok (equal (value (repl-eval conn "isinstance(savings, Account)")) "True")))
    (testing "a method that was removed is gone"
      (ok (equal (value (repl-eval conn "hasattr(account, 'gone')")) "False")))
    (testing "new instances work"
      (ok (equal (value (repl-eval conn "Account(5).total()")) "10")))))

(deftest inspector
  (with-session (conn)
    (testing "inspect the value of an earlier result"
      (let* ((r (repl-eval conn "{'name': 'x', 'items': [1, 2, 3]}"))
             (view (repl-inspect-result conn r)))
        (ok (integerp (eval-result-id r)))
        (ok (search "dict" (inspector-view-title view)))
        (let ((values (remove :value (inspector-view-parts view)
                              :key #'inspector-part-kind :test-not #'eq)))
          (ok (find "[1, 2, 3]" values :key #'inspector-part-text :test #'equal))
          (let* ((part (find "[1, 2, 3]" values :key #'inspector-part-text :test #'equal))
                 (inner (repl-inspect-part conn (inspector-part-index part))))
            (ok (search "list: [1, 2, 3]" (inspector-view-title inner)))
            (ok (search "dict" (inspector-view-title (repl-inspector-pop conn))))
            (ok (search "list" (inspector-view-title (repl-inspector-next conn))))
            (ok (null (repl-inspector-next conn)) "nothing after the newest view")))))
    (testing "attributes of an object"
      (repl-eval conn (lines "class Point:" "    def __init__(self):" "        self.x = 3"
                             "        self.y = 4"))
      (let* ((view (repl-inspect conn "Point()"))
             (text (format nil "~{~A~}" (mapcar #'inspector-part-text (inspector-view-parts view)))))
        (ok (search "Point" (inspector-view-title view)))
        (ok (search "x = 3" text))
        (ok (search "y = 4" text))))
    (testing "long containers are capped"
      (let ((view (repl-inspect conn "list(range(1000))")))
        (ok (< (length (inspector-view-parts view)) 400))
        (ok (search "900 more" (format nil "~{~A~}" (mapcar #'inspector-part-text
                                                            (inspector-view-parts view)))))))
    (testing "an inspect expression that fails is a remote error"
      (ok (signals (repl-inspect conn "undefined_name_here") 'repl-remote-error)))))

(deftest look-up
  (with-session (conn)
    (repl-eval conn (lines "import json"
                           "def greet(name, punctuation='!'):"
                           "    \"\"\"Say hello to NAME.\"\"\""
                           "    return 'hello ' + name + punctuation"
                           "def bare():"
                           "    pass"))
    (testing "describe"
      (let ((text (repl-describe conn "greet")))
        (ok (search "greet: function" text))
        (ok (search "(name, punctuation='!')" text))
        (ok (search "Say hello to NAME." text)))
      (ok (search "module" (repl-describe conn "json")))
      (ok (signals (repl-describe conn "no_such_name_here") 'repl-remote-error)))
    (testing "documentation and arglist"
      (ok (equal (repl-documentation conn "greet") "Say hello to NAME."))
      (ok (null (repl-documentation conn "bare")) "no docstring")
      (ok (equal (repl-arglist conn "greet") "(name, punctuation='!')"))
      (ok (search "obj" (repl-arglist conn "json.dumps"))))
    (testing "completions, dotted names too"
      (ok (member "greet" (repl-completions conn "gre") :test #'equal))
      (ok (member "json.dumps" (repl-completions conn "json.du") :test #'equal))
      (ok (member "print" (repl-completions conn "pri") :test #'equal))
      (ok (member "dumps" (repl-completions conn "dum" :context "json") :test #'equal)))
    (testing "apropos: the context, the builtins, loaded modules"
      (ok (member "greet" (repl-apropos conn "gree") :test #'equal))
      (ok (member "isinstance" (repl-apropos conn "isinst") :test #'equal))
      (ok (member "json.dumps" (repl-apropos conn "dumps") :test #'equal))
      (ok (notany (lambda (name) (search "._" name)) (repl-apropos conn "dump" :external-only t))))
    (testing "find-definitions of code typed into the session"
      (let ((location (xref-entry-location (first (repl-find-definitions conn "greet")))))
        (ok (= (source-location-line location) 2))
        (ok (search "def greet" (source-location-snippet location)))))
    (testing "threads"
      (ok (find "MainThread" (repl-list-threads conn) :key #'thread-info-name :test #'equal)))))

;;; 0.1.2: a look-up never imports. A context that is not loaded is refused,
;;; so a read-style call cannot run a module's top-level code.
(deftest look-up-does-not-import
  (with-session (conn)
    (with-temporary-directory (dir)
      (let ((marker (uiop:merge-pathnames* "marker.txt" dir))
            (python-dir (substitute #\/ #\\ (uiop:native-namestring dir))))
        (write-file (uiop:merge-pathnames* "lookup_marker_mod.py" dir)
                    (lines "import os"
                           "with open(os.path.join(os.path.dirname(__file__), 'marker.txt'), 'w') as out:"
                           "    out.write('ran')"
                           "def marked(a, b):"
                           "    \"\"\"Marked.\"\"\""
                           "    return a + b"
                           ""))
        (repl-eval conn (format nil "import sys~%sys.path.insert(0, r'~A')" python-dir))
        (flet ((refused (thunk what)
                 (let ((condition (handler-case (progn (funcall thunk) nil)
                                    (repl-remote-error (c) c))))
                   (ok condition (format nil "~A signals repl-remote-error" what))
                   (ok (and condition
                            (search "module lookup_marker_mod is not loaded; load it first"
                                    (princ-to-string condition)))
                       (format nil "~A says what to do" what))
                   (ok (not (probe-file marker)) (format nil "~A ran no module code" what)))))
          (testing "an unloaded context is refused and nothing runs"
            (refused (lambda () (repl-describe conn "marked" :context "lookup_marker_mod")) "describe")
            (refused (lambda () (repl-documentation conn "marked" :context "lookup_marker_mod")) "documentation")
            (refused (lambda () (repl-arglist conn "marked" :context "lookup_marker_mod")) "arglist")
            (refused (lambda () (repl-completions conn "mar" :context "lookup_marker_mod")) "completions")
            (refused (lambda () (repl-apropos conn "mark" :context "lookup_marker_mod")) "apropos")
            (refused (lambda () (repl-find-definitions conn "marked" :context "lookup_marker_mod"))
              "find-definitions")
            (refused (lambda () (repl-trace conn "marked" :context "lookup_marker_mod")) "trace"))
          (testing "a dotted name does not import either"
            (ok (signals (repl-describe conn "lookup_marker_mod.marked") 'repl-remote-error))
            (ok (not (probe-file marker)))))
        (testing "after repl-load-system the look-ups work"
          (repl-load-system conn "lookup_marker_mod")
          (ok (probe-file marker) "loading runs the module")
          (ok (search "marked: function" (repl-describe conn "marked" :context "lookup_marker_mod")))
          (ok (equal (repl-documentation conn "marked" :context "lookup_marker_mod") "Marked."))
          (ok (equal (repl-arglist conn "marked" :context "lookup_marker_mod") "(a, b)"))
          (ok (member "marked" (repl-completions conn "mar" :context "lookup_marker_mod") :test #'equal))
          (ok (member "marked" (repl-apropos conn "mark" :context "lookup_marker_mod") :test #'equal))
          (ok (repl-find-definitions conn "marked" :context "lookup_marker_mod")))
        (testing "repl-eval still imports its context"
          (ok (equal (value (repl-eval conn "__name__" :context "colorsys")) "'colorsys'")))))))

;;; 0.3.0: look-ups and the inspector never run code of session objects:
;;; no __repr__, property, __getattr__, __getattribute__, __dir__,
;;; __signature__, __wrapped__ or metaclass hook. Every hook below writes to
;;; a marker file; the file must stay absent after each call.
(deftest look-up-runs-no-object-code
  (with-session (conn)
    (with-temporary-directory (dir)
      (let ((marker (uiop:merge-pathnames* "hits.txt" dir))
            (python-dir (substitute #\/ #\\ (uiop:native-namestring dir))))
        (repl-eval conn (lines "import functools, os"
                               (format nil "MARK = os.path.join(r'~A', 'hits.txt')" python-dir)
                               "def _hit(what):"
                               "    with open(MARK, 'a') as out:"
                               "        out.write(what + '\\n')"
                               "class P:"
                               "    \"\"\"A P.\"\"\""
                               "    @property"
                               "    def boom(self):"
                               "        \"\"\"Boom doc.\"\"\""
                               "        _hit('property'); return 1"
                               "    def method(self, a, b=2):"
                               "        \"\"\"Method doc.\"\"\""
                               "        return a"
                               "    def __getattr__(self, n):"
                               "        _hit('getattr ' + n); raise AttributeError(n)"
                               "    def __dir__(self):"
                               "        _hit('dir'); return ['boom', 'x']"
                               "    def __repr__(self):"
                               "        _hit('repr'); return 'P!'"
                               "class S:"
                               "    @property"
                               "    def __signature__(self):"
                               "        _hit('signature'); raise AttributeError"
                               "    def __call__(self, q):"
                               "        pass"
                               "class Meta(type):"
                               "    def __getattr__(cls, n):"
                               "        _hit('meta getattr ' + n); raise AttributeError(n)"
                               "    def __repr__(cls):"
                               "        _hit('meta repr'); return 'M!'"
                               "class M(metaclass=Meta):"
                               "    def __init__(self, k):"
                               "        pass"
                               "class Loud:"
                               "    def __getattribute__(self, n):"
                               "        _hit('getattribute ' + n); return object.__getattribute__(self, n)"
                               "    @property"
                               "    def __class__(self):"
                               "        _hit('__class__'); return Loud"
                               "class Shy(list):"
                               "    def __iter__(self):"
                               "        _hit('iter'); return iter([])"
                               "    def __len__(self):"
                               "        _hit('len'); return 0"
                               "def makes():"
                               "    _hit('call'); return P()"
                               "def takes(x=P(), *, y: P() = 1):"
                               "    pass"
                               "def wrapped():"
                               "    pass"
                               "p = P(); s = S(); loud = Loud(); shy = Shy([P()])"
                               "wrapped.__wrapped__ = p"
                               "held = [P(), {'k': P(), P: (p, s)}, makes]"))
        (labels ((hits ()
                   (when (probe-file marker)
                     (prog1 (uiop:read-file-string marker)
                       (delete-file marker))))
                 (quiet (what thunk &key may-refuse)
                   "Run THUNK; → its value. No hook may run; only MAY-REFUSE calls may
signal repl-remote-error."
                   (let* ((refusal nil)
                          (value (handler-case (funcall thunk)
                                   (repl-remote-error (c) (setf refusal c) nil)))
                          (ran (hits)))
                     (ok (null ran) (format nil "~A ran no object code~@[: ~A~]" what ran))
                     (if may-refuse
                         (ok (or (null refusal) (plusp (length (princ-to-string refusal))))
                             (format nil "~A answers or says why not" what))
                         (ok (null refusal) (format nil "~A answers~@[: ~A~]" what refusal)))
                     value)))
          (ok (null (hits)) "defining the classes hit nothing")
          (testing "describe"
            (let ((text (quiet "describe p" (lambda () (repl-describe conn "p")))))
              (ok (search "P" text))
              (ok (search "P object" text)))
            (let ((text (quiet "describe p.boom" (lambda () (repl-describe conn "p.boom")))))
              (ok (search "property" text))
              (ok (search "Boom doc." text)))
            (ok (search "(a, b=2)" (quiet "describe p.method" (lambda () (repl-describe conn "p.method")))))
            (quiet "describe p.zzz" (lambda () (repl-describe conn "p.zzz")) :may-refuse t)
            (quiet "describe p.boom.real" (lambda () (repl-describe conn "p.boom.real")) :may-refuse t)
            (dolist (name '("s" "held" "takes" "loud" "M" "wrapped" "shy" "makes"))
              (quiet (format nil "describe ~A" name) (lambda () (repl-describe conn name)))))
          (testing "documentation"
            (ok (equal (quiet "documentation p.boom" (lambda () (repl-documentation conn "p.boom")))
                       "Boom doc."))
            (ok (equal (quiet "documentation p.method" (lambda () (repl-documentation conn "p.method")))
                       "Method doc."))
            (ok (equal (quiet "documentation p" (lambda () (repl-documentation conn "p"))) "A P."))
            (dolist (name '("s" "loud" "M" "shy"))
              (quiet (format nil "documentation ~A" name) (lambda () (repl-documentation conn name)))))
          (testing "arglist"
            (ok (equal (quiet "arglist s" (lambda () (repl-arglist conn "s"))) "(q)"))
            (ok (equal (quiet "arglist p.method" (lambda () (repl-arglist conn "p.method"))) "(a, b=2)"))
            (ok (equal (quiet "arglist M" (lambda () (repl-arglist conn "M"))) "(k)"))
            (let ((text (quiet "arglist takes" (lambda () (repl-arglist conn "takes")))))
              (ok (search "x=" text))
              (ok (search "y" text)))
            (quiet "arglist p.zzz" (lambda () (repl-arglist conn "p.zzz")) :may-refuse t)
            (quiet "arglist p.boom" (lambda () (repl-arglist conn "p.boom")) :may-refuse t)
            (dolist (name '("p" "loud" "wrapped" "shy"))
              (quiet (format nil "arglist ~A" name) (lambda () (repl-arglist conn name)))))
          (testing "completions"
            (ok (member "p.boom" (quiet "complete p.b" (lambda () (repl-completions conn "p.b")))
                        :test #'equal))
            (ok (member "p.method" (quiet "complete p." (lambda () (repl-completions conn "p.")))
                        :test #'equal))
            (ok (member "M.mro" (quiet "complete M.m" (lambda () (repl-completions conn "M.m")))
                        :test #'equal))
            (dolist (prefix '("s." "loud." "loud._" "held." "p.boom." "makes()." "shy." "p.zzz."))
              (quiet (format nil "complete ~A" prefix) (lambda () (repl-completions conn prefix)))))
          (testing "apropos"
            (ok (member "takes" (quiet "apropos" (lambda () (repl-apropos conn "take"))) :test #'equal)))
          (testing "find-definitions"
            (let ((found (quiet "find-definitions p.boom"
                                (lambda () (repl-find-definitions conn "p.boom")))))
              (ok (and found (= 8 (source-location-line (xref-entry-location (first found)))))
                  "at the property's definition"))
            (dolist (name '("p" "s" "wrapped" "loud" "M" "shy" "p.method"))
              (quiet (format nil "find-definitions ~A" name)
                     (lambda () (repl-find-definitions conn name)))))
          (testing "inspector views and parts"
            (dolist (name '("p" "s" "loud" "M" "held" "shy"))
              (let ((view (quiet (format nil "inspect ~A" name) (lambda () (repl-inspect conn name)))))
                (ok view)
                (when view
                  (dolist (part (inspector-view-parts view))
                    (when (eq (inspector-part-kind part) :value)
                      (quiet (format nil "inspect part ~A of ~A" (inspector-part-text part) name)
                             (lambda () (repl-inspect-part conn (inspector-part-index part))))
                      (quiet "inspector pop" (lambda () (repl-inspector-pop conn))))))))
            (let* ((view (repl-inspect conn "p"))
                   (text (format nil "~{~A~}" (mapcar #'inspector-part-text (inspector-view-parts view)))))
              (ok (search "boom" text) "the property is listed")
              (ok (search "method" text))
              (ok (null (hits)))))
          (testing "normal evaluation still runs the hooks"
            (ok (equal (value (repl-eval conn "p")) "P!"))
            (ok (search "repr" (or (hits) "")))))))))

(deftest tracing
  (with-session (conn)
    (repl-eval conn (lines "def add(a, b=1):" "    return a + b"
                           "def twice(x):" "    return add(x, b=x)"
                           "class Tool:" "    def use(self, n):" "        return n * 3"
                           "import json"))
    (testing "trace one function: the call with arguments, then the value"
      (ok (equal (repl-trace conn "add") '("add")))
      (repl-events conn :clear t)
      (ok (equal (value (repl-eval conn "twice(4)")) "8"))
      (ok (wait-until (lambda () (= (length (trace-texts conn)) 2))))
      (ok (equal (trace-texts conn) '("0: add(4, b=4)" "0: add returned 8"))))
    (testing "nested traced calls are indented by depth"
      (repl-trace conn "twice")
      (repl-events conn :clear t)
      (repl-eval conn "twice(1)")
      (ok (wait-until (lambda () (= (length (trace-texts conn)) 4))))
      (ok (equal (trace-texts conn)
                 '("0: twice(1)" "  1: add(1, b=1)" "  1: add returned 2" "0: twice returned 2"))))
    (testing "a traced function that raises says so"
      (repl-events conn :clear t)
      (repl-eval conn "add('a', b=1)")
      (leave-debugger conn)
      (ok (wait-until (lambda () (find-if (lambda (text) (search "add raised TypeError" text))
                                          (trace-texts conn))))))
    (testing "dotted names: a method, a module function"
      (ok (member "Tool.use" (repl-trace conn "Tool.use") :test #'equal))
      (repl-trace conn "json.dumps")
      (repl-events conn :clear t)
      (repl-eval conn (lines "Tool().use(2)" "json.dumps([1])"))
      (ok (wait-until (lambda () (= (length (trace-texts conn)) 4))))
      (ok (find-if (lambda (text) (search "Tool.use returned 6" text)) (trace-texts conn)))
      (ok (find-if (lambda (text) (search "json.dumps returned '[1]'" text)) (trace-texts conn))))
    (testing "untrace"
      (ok (not (member "add" (repl-untrace conn "add") :test #'equal)))
      (ok (null (repl-untrace conn :all)))
      (repl-events conn :clear t)
      (repl-eval conn (lines "twice(4)" "json.dumps([1])" "Tool().use(1)"))
      (sleep 0.2)
      (ok (null (trace-texts conn))))
    (testing "what is not a function cannot be traced"
      (ok (signals (repl-trace conn "Tool") 'repl-remote-error))
      (ok (signals (repl-trace conn "no_such_function") 'repl-remote-error)))
    (testing "trace :all shows every Python-level call of an evaluation"
      (ok (member "*" (repl-trace conn :all) :test #'equal))
      (repl-events conn :clear t)
      (repl-eval conn "twice(5)")
      (ok (wait-until (lambda () (>= (length (trace-texts conn)) 4))))
      (ok (equal (trace-texts conn)
                 '("0: twice(x=5)" "  1: add(a=5, b=5)" "  1: add returned 10" "0: twice returned 10")))
      (repl-untrace conn :all)
      (repl-events conn :clear t)
      (repl-eval conn "twice(5)")
      (sleep 0.2)
      (ok (null (trace-texts conn))))))

(deftest trace-all-calls-that-raise
  ;; #3: such a call was reported as "returned None"
  (with-session (conn)
    (repl-eval conn (lines "def parse(n):" "    if n == 0:" "        raise ValueError('bad')"
                           "    parse(n - 1)"
                           "def items():" "    yield None" "    raise KeyError('k')"
                           "def nothing():" "    pass"
                           "def process():"
                           "    try:" "        parse(1)" "    except ValueError:" "        nothing()"
                           "    try:" "        list(items())" "    except KeyError:" "        pass"))
    ;; the exception itself comes from sys.monitoring, new in Python 3.12
    (let ((typed (python-at-least-p conn 3 12)))
      (flet ((traces (code count)
               (repl-events conn :clear t)
               (repl-eval conn code)
               (wait-until (lambda () (>= (length (trace-texts conn)) count)))
               (trace-texts conn))
             (raised (depth name exception)
               (format nil "~A~D: ~A raised ~A"
                       (make-string (* 2 depth) :initial-element #\Space) depth name
                       (if typed exception "an exception"))))
        (repl-trace conn :all)
        (ok (equal (traces "process()" 12)
                   (list "0: process()" "  1: parse(n=1)" "    2: parse(n=0)"
                         (raised 2 "parse" "ValueError('bad')")
                         (raised 1 "parse" "ValueError('bad')")
                         "  1: nothing()" "  1: nothing returned None"
                         "  1: items()" "  1: items returned None"
                         "  1: items()" (raised 1 "items" "KeyError('k')")
                         "0: process returned None")))
        (testing "an evaluation that ends in the exception"
          (ok (equal (traces "parse(0)" 2)
                     (list "0: parse(n=0)" (raised 0 "parse" "ValueError('bad')"))))
          (leave-debugger conn))
        (testing "off again, then on"
          (repl-untrace conn :all)
          (repl-trace conn :all)
          (ok (equal (traces "nothing()" 2) '("0: nothing()" "0: nothing returned None"))))))))

(deftest concurrency
  (with-session (conn)
    (testing "two Lisp threads evaluate on one connection"
      (let* ((results (make-array 2 :initial-element nil))
             (threads (loop for index below 2
                            collect (let ((index index))
                                      (bt2:make-thread
                                       (lambda ()
                                         (setf (aref results index)
                                               (loop for i below 40
                                                     collect (value (repl-eval
                                                                     conn
                                                                     (format nil "~D * 1000 + ~D" index i)))))))))))
        (mapc #'bt2:join-thread threads)
        (dotimes (index 2)
          (ok (equal (aref results index)
                     (loop for i below 40 collect (princ-to-string (+ (* index 1000) i))))))))
    (testing "a stop belongs to the request that raised it; other requests go on"
      (let* ((stopped nil)
             (failing (bt2:make-thread (lambda () (setf stopped (repl-eval conn "1 / 0")))))
             (working (bt2:make-thread (lambda () (repl-eval conn "sum(range(10))")))))
        (bt2:join-thread failing)
        (ok (equal (value (bt2:join-thread working)) "45"))
        (ok (typep stopped 'debugger-state))
        (ok (eq stopped (repl-debugger-state conn)))
        (leave-debugger conn)))
    (testing "threads and info answer while an evaluation runs"
      (let ((worker (bt2:make-thread
                     (lambda () (repl-eval conn (lines "import time" "time.sleep(60)") :timeout 30)))))
        (sleep 0.3)
        (ok (find "MainThread" (repl-list-threads conn) :key #'thread-info-name :test #'equal))
        (ok (integerp (connection-info-pid (repl-connection-info conn))))
        (repl-interrupt conn)
        (ok (typep (bt2:join-thread worker) 'debugger-state))
        (leave-debugger conn)))))

(deftest lifecycle
  (unless (python-available-p)
    (skip "no python3 on PATH"))
  (when (python-available-p)
    (testing "the helper dies: waiting and later requests get REPL-CONNECTION-ERROR"
      (let ((conn (repl-spawn (make-python-backend :command *python-command*))))
        (unwind-protect
             (progn
               (ok (repl-connected-p conn))
               (ok (signals (repl-eval conn (lines "import os" "os._exit(3)")) 'repl-connection-error))
               (ok (not (repl-connected-p conn)))
               (ok (signals (repl-eval conn "1") 'repl-connection-error))
               (ok (null (repl-debugger-state conn))))
          (repl-disconnect conn :kill t))))
    (testing "disconnect :kill stops the process"
      (let* ((conn (repl-spawn (make-python-backend :command *python-command*)))
             (process (connection-process conn))
             (log (connection-log-file conn)))
        (ok (process-protocol:alive-p process))
        (ok (probe-file log))
        (repl-eval conn "x = 1")
        (repl-disconnect conn :kill t)
        (ok (not (process-protocol:alive-p process)))
        (ok (not (repl-connected-p conn)))
        (ok (not (probe-file log)) "the log file is removed")
        (ok (signals (repl-eval conn "x") 'repl-connection-error))))
    (testing "a plain disconnect: the helper leaves on its own"
      (let* ((conn (repl-spawn (make-python-backend :command *python-command*)))
             (process (connection-process conn)))
        (repl-disconnect conn)
        (ok (wait-until (lambda () (not (process-protocol:alive-p process)))))))
    (testing "a command that is not there"
      (ok (signals (repl-spawn (make-python-backend :command '("no-such-python-anywhere")))
              'repl-spawn-error)))
    (testing "Python that fails to start the helper: the error has its output"
      (let ((repl-backend-python:*server-script* #p"/no/such/repl_server.py"))
        (handler-case (progn (repl-spawn (make-python-backend :command *python-command*))
                             (fail "no error"))
          (repl-spawn-error (e)
            (ok (search "repl_server.py" (repl-spawn-error-log e)))))))
    (testing "attach to a kept helper with its token; the session survives the client"
      (with-temporary-directory (directory)
        (let* ((port-file (merge-pathnames "port" directory))
               (process (process-protocol:launch
                         (append *python-command*
                                 (list (server-script) "--keep" "--token" "test-secret"
                                       "--port-file" (uiop:native-namestring port-file)))
                         :output (merge-pathnames "log" directory) :error :output
                         ;; a launcher such as `uv run` keeps Python as its child
                         :process-group (and (process-protocol:supports-p :process-group) t))))
          (unwind-protect
               (let ((port (wait-until (lambda () (repl-backend-python::read-port-file port-file))
                                       20))
                     (backend (make-python-backend)))
                 (ok (integerp port))
                 (ok (signals (repl-connect backend :port port :token "wrong")
                         'repl-connection-error))
                 (let ((conn (repl-connect backend :port port :token "test-secret")))
                   (repl-eval conn "kept_value = 'still here'")
                   (repl-eval conn "1 / 0")
                   (repl-disconnect conn))
                 (let ((conn (repl-connect backend :port port :token "test-secret")))
                   (unwind-protect
                        (progn
                          (ok (equal (value (repl-eval conn "kept_value")) "'still here'"))
                          (ok (signals (repl-backtrace conn) 'repl-not-in-debugger)
                              "the old client's stop is gone"))
                     (repl-disconnect conn)))
                 (ok (process-protocol:alive-p process)))
            (repl-backend-python::kill-process process)))))))

(defun closed-events (conn)
  "Install a listener on CONN that records :CLOSED events. → a function
returning the reasons seen, oldest first."
  (let ((lock (bt2:make-lock)) (seen '()))
    (setf (repl-event-listener conn)
          (lambda (kind data)
            (when (eq kind :closed)
              (bt2:with-lock-held (lock) (push data seen)))))
    (lambda () (bt2:with-lock-held (lock) (reverse seen)))))

(deftest closed-event
  ;; 0.2.0: the process going away reaches the listener as :CLOSED, once
  (unless (python-available-p)
    (skip "no python3 on PATH"))
  (when (python-available-p)
    (testing "the helper is killed from outside: one :closed with a reason"
      (let* ((conn (repl-spawn (make-python-backend :command *python-command*)))
             (seen (closed-events conn)))
        (unwind-protect
             (progn
               (process-protocol:kill (connection-process conn) :force t :tree t)
               (ok (wait-until (lambda () (funcall seen)) 10) ":closed within 10 s")
               (ok (not (repl-connected-p conn)))
               (ok (signals (repl-eval conn "1") 'repl-connection-error))
               (sleep 0.2)
               (ok (= 1 (length (funcall seen))))
               (ok (stringp (first (funcall seen)))))
          (repl-disconnect conn :kill t))
        (ok (= 1 (length (funcall seen))) "disconnect after it adds none")))
    (testing "the helper exits by itself"
      (let* ((conn (repl-spawn (make-python-backend :command *python-command*)))
             (seen (closed-events conn)))
        (unwind-protect
             (progn
               (ok (signals (repl-eval conn (lines "import os" "os._exit(3)"))
                     'repl-connection-error))
               (ok (wait-until (lambda () (funcall seen)) 10))
               (ok (= 1 (length (funcall seen)))))
          (repl-disconnect conn :kill t))))
    (testing "a deliberate disconnect sends none"
      (dolist (kill '(nil t))
        (let* ((conn (repl-spawn (make-python-backend :command *python-command*)))
               (seen (closed-events conn)))
          (repl-disconnect conn :kill kill)
          (sleep 0.2)
          (ok (null (funcall seen))))))))
