(in-package #:repl-backend-python/tests)

(defparameter *python-phrases*
  (list :value '("1+2" "3")
        :output (list (lines "print('hi')" "42") "hi")
        :state '("conformance_s = 41" "conformance_s + 1" "42")
        :error (list (lines "def conformance_e(n):"
                            "    raise ValueError('boom %d' % n)"
                            "conformance_e(1)")
                     "boom 1")
        :long (lines "import time" "while True:" "    time.sleep(0.01)")
        :context '("json" "__name__" "json")
        :load-unit (lambda (conn directory)
                     (write-file (merge-pathnames "conformance_unit.py" directory)
                                 (lines "def f():" "    return 'unit-loaded'" ""))
                     (repl-eval conn (format nil "import sys~%sys.path.insert(0, ~S)"
                                             (uiop:native-namestring directory)))
                     '("conformance_unit" "conformance_unit.f()" "unit-loaded" "conformance_unit.f"))
        :redefine (list (lines "def conformance_r(n=0):" "    return 'one'")
                        (lines "def conformance_r(n=0):" "    return 'two'")
                        "conformance_r()" "one" "two")
        :bad-code (list (lines "def conformance_b(:" "    pass") 1)
        ;; frame 0 of the :error stop is conformance_e, where n is 1
        :frame-eval '("n + 41" "42")
        :step (lines "def conformance_step(x):"
                     "    y = x + 1"
                     "    return y * 2"
                     "breakpoint()"
                     "conformance_step(1)")
        :inspect '("[1, 2, 3]" "list")
        :describe '("len" "built-in function")
        :documentation '("len" "number of items")
        :arglist '("divmod" "(x, y")
        :completions '("conformance_" "conformance_s")
        :apropos '("conformance_s" "conformance_s")
        :trace '("conformance_r" "conformance_r()" "conformance_r returned")
        :concurrent
        (lambda (i)
          (list (format nil "print('c~D-out')~%~D * 7" i i)
                (format nil "~D" (* i 7))
                (format nil "c~D-out" i)))
        :trace-values
        '("conformance_r" "conformance_r(4)" "conformance_r(4)" "returned 'two'")
        :compile-file
        (lambda (conn directory)
          (declare (ignore conn))
          (let ((file (merge-pathnames "conformance_file.py" directory)))
            (write-file file (lines "def f():" "    return 'from-file'" ""))
            (list file "conformance_file.f()" "from-file")))
        :reload-unit
        (lambda (conn directory version)
          (declare (ignore conn))
          (let ((file (merge-pathnames "conformance_reload.py" directory)))
            (write-file file (lines "def f():" (format nil "    return 'version-~D'" version) ""))
            (list (uiop:native-namestring file) "conformance_reload.f()" (format nil "version-~D" version))))
        :inspect-result
        '("[1, 2, 3]" "list")
        :eval-while-stopped
        '("6 * 7" "42")
        :continue
        (list (lines "breakpoint()" "'went-on'") "CONTINUE" "went-on")
        :output-before-stop
        (list (lines "print('half')" "1 / 0") "half"))
  "Phrases for a Python session.")

(deftest python-conformance
  (with-session (conn)
    (repl-protocol/conformance:run-capability-conformance conn *python-phrases*)))

(deftest capabilities
  (with-session (conn)
    (let ((capabilities (repl-capabilities conn)))
      (ok (null (set-difference capabilities (known-capabilities))) "only known keywords")
      (ok (null (set-difference '(:eval :output :interrupt :eval-context :namespaces
                                  :load-unit :reload-unit :compile-string :compile-file
                                  :compiler-notes :redefine-function :redefine-class-in-place
                                  :break-on-error :backtrace :frame-locals :frame-source
                                  :eval-in-frame :step :inspect :inspect-frame-var
                                  :inspect-condition :describe :documentation :arglist
                                  :completions :apropos :find-definitions :trace-function
                                  :trace-all :trace-values :threads)
                                capabilities)))
      (dolist (missing '(:restarts :restart-frame :return-from-frame :patch-live-frame
                         :inspect-actions :xref :macroexpand :kill-thread :channels))
        (ng (repl-capability-p conn missing) (format nil "no ~(~A~)" missing))))))
