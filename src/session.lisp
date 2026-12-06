(in-package #:repl-backend-python)

;;; The repl-protocol operations on a Python session.

(defparameter *python-capabilities*
  '(:eval :output :interrupt :eval-context :namespaces
    :load-unit :reload-unit
    :compile-string :compile-file :compiler-notes
    :redefine-function :redefine-class-in-place
    :break-on-error :backtrace :frame-locals :frame-source :eval-in-frame :step
    :inspect :inspect-frame-var :inspect-condition
    :describe :documentation :arglist :completions :apropos :find-definitions
    :trace-function :trace-all :trace-values
    :threads)
  "What a Python session can do. Not here: :RESTARTS, :RESTART-FRAME,
:RETURN-FROM-FRAME, :PATCH-LIVE-FRAME, :INSPECT-ACTIONS, :XREF, :MACROEXPAND,
:KILL-THREAD, :CHANNELS.")

(defmethod repl-capabilities ((conn python-connection))
  *python-capabilities*)

(defun context-name (package context)
  "The module name for the wire. :PACKAGE is the Lisp name of :CONTEXT and wins."
  (let ((name (or package context)))
    (etypecase name
      (null :null)
      (string name)
      (symbol (string-downcase name)))))

(defun file-name (file)
  (etypecase file
    (null :null)
    (string file)
    (pathname (uiop:native-namestring file))))

;;; Connection info

(defmethod repl-connection-info ((conn python-connection))
  (let ((info (ask conn "info" '())))
    (make-instance 'connection-info
                   :pid (jget info "pid")
                   :language :python
                   :implementation (jget info "implementation")
                   :version (jget info "version")
                   :features (jlist info "features")
                   :context (jget info "context")
                   :server-version (jget info "server_version"))))

;;; Evaluation

(defmethod repl-eval ((conn python-connection) string
                      &key package context (timeout *repl-timeout*))
  "Run STRING in module CONTEXT (default __main__) as the interactive
interpreter would: the value of a trailing expression is the one value, and
None gives no values. Code that does not parse is an aborted result."
  (run conn "eval" `(("code" . ,string) ("context" . ,(context-name package context)))
       :timeout timeout))

(defmethod repl-interrupt ((conn python-connection) &key thread)
  "Raise KeyboardInterrupt in the running evaluation (always the main thread)."
  (declare (ignore thread))
  (post conn "interrupt" '() :wait nil)
  t)

(defmethod repl-load-system ((conn python-connection) name)
  "Import module NAME, or the .py file NAME (its directory joins sys.path);
import it again when it is already loaded. The top name is bound in __main__."
  (run conn "load" `(("name" . ,(file-name name)))))

(defmethod repl-compile-string ((conn python-connection) string
                                &key package context filename position line
                                  (timeout *repl-timeout*))
  "Define STRING in module CONTEXT as code of FILENAME starting at LINE
(1-based), or at character POSITION (0-based) of the file on the helper's
disk. A class that exists in the module is patched in place."
  (run conn "compile" `(("code" . ,string)
                        ("context" . ,(context-name package context))
                        ("filename" . ,(file-name filename))
                        ("position" . ,(opt position))
                        ("line" . ,(opt line)))
       :timeout timeout))

(defmethod repl-compile-file ((conn python-connection) pathname &key load)
  "Compile the file for its notes; with LOAD also load it as REPL-LOAD-SYSTEM does."
  (run conn "compile-file" `(("path" . ,(file-name pathname)) ("load" . ,(and load t)))))

;;; Debugger

(defun stop-argument (state)
  (cons "stop" (debugger-state-id state)))

(defun in-stop (conn op &rest arguments)
  "Ask OP about the innermost stop."
  (let ((state (session-require-debugger conn)))
    (ask conn op (cons (stop-argument state) arguments) :state state)))

(defmethod repl-backtrace ((conn python-connection) &key (start 0) end)
  (parse-frames (in-stop conn "backtrace" (cons "start" start) (cons "end" (opt end)))))

(defmethod repl-frame-locals ((conn python-connection) frame)
  (map 'list (lambda (local)
               (make-instance 'frame-local :name (jget local "name")
                                           :id (jget local "id")
                                           :value (jget local "value")))
       (in-stop conn "frame-locals" (cons "frame" frame))))

(defmethod repl-frame-source ((conn python-connection) frame)
  (parse-location (in-stop conn "frame-source" (cons "frame" frame))))

(defmethod repl-eval-in-frame ((conn python-connection) frame string
                               &key package context (timeout *repl-timeout*))
  "Run STRING with FRAME's globals and locals. → the printed value (a string),
or a deeper DEBUGGER-STATE when it raised."
  (declare (ignore package context))
  (let* ((state (session-require-debugger conn))
         (result (run conn "frame-eval" `(,(stop-argument state) ("frame" . ,frame) ("code" . ,string))
                      :timeout timeout :state state)))
    (cond ((not (typep result 'eval-result)) result)
          ((eval-result-aborted-p result)
           (error 'repl-remote-error :reason (eval-result-reason result)))
          (t (session-note-output conn (eval-result-output result))
             (or (first (eval-result-values result)) "None")))))

(defun stop-at-level (conn level)
  "The stop of LEVEL, or the innermost one."
  (if level
      (or (find-stop conn #'debugger-state-level level)
          (error 'repl-not-in-debugger))
      (session-require-debugger conn)))

(defmethod repl-invoke-restart ((conn python-connection) restart
                                &key level (timeout *repl-timeout*))
  "ABORT ends the run as an aborted result. RETRY (an error stop) runs the
same code again. CONTINUE (a breakpoint or step stop) goes on."
  (let* ((state (stop-at-level conn level))
         (count (length (debugger-state-restarts state))))
    (unless (and (integerp restart) (< -1 restart count))
      (error 'repl-invalid-restart :index restart :count count))
    (run conn "restart" `(,(stop-argument state) ("index" . ,restart))
         :timeout timeout :state state)))

(defmethod repl-step ((conn python-connection) frame
                      &key (mode :into) (timeout *repl-timeout*))
  "Resume a breakpoint() or step stop: to the next line anywhere (:INTO), in
FRAME (:NEXT), or in FRAME's caller (:OUT)."
  (check-type mode (member :into :next :out))
  (let ((state (session-require-debugger conn)))
    (run conn "step" `(,(stop-argument state) ("frame" . ,frame)
                       ("mode" . ,(string-downcase mode)))
         :timeout timeout :state state)))

;;; Inspector

(defun parse-view (view)
  (and view
       (make-instance 'inspector-view
                      :title (jget view "title")
                      :id (jget view "id")
                      :parts (loop for part in (jlist view "parts")
                                   collect (make-instance
                                            'inspector-part
                                            :kind (if (equal (jget part "kind") "value") :value :text)
                                            :text (jget part "text")
                                            :index (jget part "index"))))))

(defmethod repl-inspect ((conn python-connection) string &key package context)
  (parse-view (ask conn "inspect" `(("code" . ,string)
                                    ("context" . ,(context-name package context))))))

(defmethod repl-inspect-result ((conn python-connection) (result eval-result) &optional (index 0))
  (parse-view (ask conn "inspect-result" `(("result" . ,(opt (eval-result-id result)))
                                           ("index" . ,index)))))

(defmethod repl-inspect-part ((conn python-connection) index)
  (parse-view (ask conn "inspect-part" `(("index" . ,index)))))

(defmethod repl-inspector-pop ((conn python-connection))
  (parse-view (ask conn "inspector-pop" '())))

(defmethod repl-inspector-next ((conn python-connection))
  (parse-view (ask conn "inspector-next" '())))

(defmethod repl-inspect-frame-var ((conn python-connection) frame var)
  "VAR is a FRAME-LOCAL-ID or a variable name."
  (parse-view (in-stop conn "inspect-frame-var" (cons "frame" frame) (cons "var" var))))

(defmethod repl-inspect-condition ((conn python-connection))
  (parse-view (in-stop conn "inspect-condition")))

;;; Look-up

(defun look-up (conn op name package context)
  (ask conn op `(("name" . ,(string name)) ("context" . ,(context-name package context)))))

(defmethod repl-describe ((conn python-connection) name &key package context)
  (look-up conn "describe" name package context))

(defmethod repl-documentation ((conn python-connection) name &key package context)
  (look-up conn "documentation" name package context))

(defmethod repl-arglist ((conn python-connection) name &key package context)
  (look-up conn "arglist" name package context))

(defmethod repl-completions ((conn python-connection) prefix &key package context)
  (coerce (ask conn "completions" `(("prefix" . ,prefix)
                                    ("context" . ,(context-name package context))))
          'list))

(defmethod repl-apropos ((conn python-connection) pattern &key package context external-only)
  "Names containing PATTERN: in CONTEXT, the builtins, and module.name for the
loaded modules. EXTERNAL-ONLY leaves out names that start with an underscore."
  (coerce (ask conn "apropos" `(("pattern" . ,pattern)
                                ("context" . ,(context-name package context))
                                ("external_only" . ,(and external-only t))))
          'list))

(defmethod repl-find-definitions ((conn python-connection) name &key package context)
  (map 'list (lambda (entry)
               (make-instance 'xref-entry :name (jget entry "name")
                                          :location (parse-location entry)))
       (look-up conn "find-definitions" name package context)))

;;; Threads

(defmethod repl-list-threads ((conn python-connection))
  (map 'list (lambda (thread)
               (make-instance 'thread-info :index (jget thread "index")
                                           :id (jget thread "id")
                                           :name (jget thread "name")
                                           :status (jget thread "status")))
       (ask conn "threads" '())))

;;; Trace

(defun trace-request (conn op spec package context)
  (coerce (ask conn op `(("spec" . ,(if (eq spec :all) ":all" (string spec)))
                         ("context" . ,(context-name package context))))
          'list))

(defmethod repl-trace ((conn python-connection) spec &key package context)
  "Trace function SPEC (a dotted name in CONTEXT), or with :ALL every
Python-level call made during evaluations. Entries are :TRACE events."
  (trace-request conn "trace" spec package context))

(defmethod repl-untrace ((conn python-connection) spec &key package context)
  (trace-request conn "untrace" spec package context))
