(in-package #:repl-backend-python/tests)

(process-backend-uiop:use-uiop-process-backend)

(defparameter *python-command*
  (let ((command (uiop:getenv "REPL_BACKEND_PYTHON_COMMAND")))
    (if (and command (plusp (length command)))
        (uiop:split-string command :separator " ")
        (default-python-command)))
  "How the tests start Python; REPL_BACKEND_PYTHON_COMMAND overrides it.")

(defun python-available-p ()
  (nth-value 1 (find-program (first *python-command*))))

(defmacro with-session ((conn) &body body)
  "Run BODY with CONN, a fresh Python session; skip when there is no Python."
  `(if (python-available-p)
       (let ((,conn (repl-spawn (make-python-backend :command *python-command*))))
         (unwind-protect (progn ,@body)
           (repl-disconnect ,conn :kill t)))
       (skip "no python3 on PATH")))

(defun lines (&rest lines)
  "LINES joined with newlines: a Python snippet."
  (format nil "~{~A~^~%~}" lines))

(defun value (result)
  "The one printed value of an EVAL-RESULT, else the object itself."
  (if (typep result 'eval-result)
      (first (eval-result-values result))
      result))

(defun python-at-least-p (conn major minor)
  "True when CONN's Python is version MAJOR.MINOR or newer."
  (destructuring-bind (have-major have-minor &rest more)
      (mapcar (lambda (part) (parse-integer part :junk-allowed t))
              (uiop:split-string (connection-info-version (repl-connection-info conn))
                                 :separator "."))
    (declare (ignore more))
    (or (> have-major major)
        (and (= have-major major) (>= have-minor minor)))))

(defun restart-named (state name)
  (let ((restart (find name (debugger-state-restarts state)
                       :key #'restart-info-name :test #'string-equal)))
    (and restart (restart-info-index restart))))

(defun leave-debugger (conn)
  (loop for state = (repl-debugger-state conn)
        while state
        do (repl-invoke-restart conn (restart-named state "ABORT"))))

(defun trace-texts (conn)
  "Texts of the queued :TRACE events, oldest first."
  (loop for event in (repl-events conn)
        when (eq (repl-event-kind event) :trace)
          collect (repl-event-data event)))

(defun wait-until (predicate &optional (seconds 5))
  "Poll PREDICATE for SECONDS. → its value, or NIL."
  (loop with deadline = (+ (get-internal-real-time) (* seconds internal-time-units-per-second))
        do (let ((value (funcall predicate)))
             (when value (return value)))
           (when (> (get-internal-real-time) deadline) (return nil))
           (sleep 0.02)))

(defun remove-directory (directory &optional (seconds 10))
  "Delete DIRECTORY and its files. Windows refuses a file a just-killed helper
still has open, so retry for SECONDS."
  (loop with deadline = (+ (get-internal-real-time) (* seconds internal-time-units-per-second))
        do (handler-case
               (return (uiop:delete-directory-tree directory :validate t
                                                             :if-does-not-exist :ignore))
             (file-error (e)
               (when (> (get-internal-real-time) deadline) (error e))
               (sleep 0.2)))))

(defmacro with-temporary-directory ((directory) &body body)
  `(let ((,directory (uiop:ensure-directory-pathname
                      (uiop:merge-pathnames*
                       (format nil "repl-python-test-~36R/" (random (expt 36 8) (make-random-state t)))
                       (uiop:temporary-directory)))))
     (ensure-directories-exist ,directory)
     (unwind-protect (progn ,@body)
       (remove-directory ,directory))))

(defun write-file (path text)
  (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
    (write-string text out))
  path)
