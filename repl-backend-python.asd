(defsystem "repl-backend-python"
  :version "0.4.1"
  :description "Python backend for repl-protocol: a live Python process as a session (eval, debugger, inspector, look-up, trace)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "repl-protocol" "0.11.1")
               (:version "process-protocol" "0.4.0")
               "json-protocol"
               "json-backend-jzon"
               (:version "io-socket" "0.3.0")
               "usocket"
               "bordeaux-threads")
  :components ((:module "src"
                :serial t
                :components ((:file "package")
                             (:file "wire")
                             (:file "backend")
                             (:file "session")))
               ;; the helper the spawned Python runs (stdlib only)
               (:module "python"
                :components ((:static-file "repl_server.py"))))
  :in-order-to ((test-op (test-op "repl-backend-python/tests"))))

(defsystem "repl-backend-python/tests"
  :depends-on ("repl-backend-python" "repl-protocol/conformance" (:version "process-backend-uiop" "0.3.9") (:version "rove" "0.15.1")
               (:version "rove-fixtures" "0.1.2")
               (:feature :sbcl (:require "sb-introspect")))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "support")
               (:file "conformance-test")
               (:file "session-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "tests failed for ~A" (component-name c)))))
