(in-package #:repl-backend-python)

;;; Starting the helper, attaching to one, leaving.

(defun default-python-command ()
  "(\"python3\") when it is on PATH, else (\"python\") (Windows installs)."
  (if (nth-value 1 (find-program "python3")) '("python3") '("python")))

(defclass python-backend (repl-backend)
  ((command :initarg :command :initform (default-python-command) :accessor backend-command
            :type list
            :documentation "Program and leading arguments that start Python; the
helper script and its options are added after them."))
  (:documentation "Python sessions through python/repl_server.py."))

(defun make-python-backend (&key (command (default-python-command)))
  "COMMAND starts the interpreter: (\"python3\"), (\"uv\" \"run\" \"python\"),
(\"/venv/bin/python\") …"
  (check-type command cons)
  (make-instance 'python-backend :command command))

(defvar *server-script* nil
  "Pathname of the helper script, or NIL for the one shipped with the system.")

(defun server-script ()
  "Native namestring of the helper script."
  (uiop:native-namestring
   (or *server-script*
       (asdf:system-relative-pathname "repl-backend-python" "python/repl_server.py"))))

;;; Connecting

(defun open-connection (backend host port token &key process log-file)
  "Connect to a helper on HOST:PORT, start the reader thread and say hello
with TOKEN. → PYTHON-CONNECTION"
  (let* ((stream (handler-case
                     (io-socket:socket-connect host port :connect-timeout *connect-timeout*
                                                         :write-timeout *write-timeout*)
                   ((or io-socket:io-timeout io-socket:io-socket-error
                        usocket:socket-error usocket:ns-error)
                       (e)
                     (error 'repl-connection-error
                            :message (format nil "cannot connect to ~A:~D" host port) :cause e))))
         (conn (make-instance 'python-connection :backend backend :process process
                                                 :stream stream :host host :port port
                                                 :log-file log-file))
         (ready nil))
    (setf (reader-thread conn)
          (bt2:make-thread (lambda () (reader-loop conn))
                           :name (format nil "python repl reader ~A:~D" host port)))
    (unwind-protect
         (let ((reply (handler-case
                          (request conn "hello" `(("token" . ,token))
                                   :timeout (or *connect-timeout* 30))
                        (repl-timeout (e)
                          (error 'repl-connection-error
                                 :message "the helper did not answer the hello" :cause e)))))
           (when (jget reply "error")
             (error 'repl-connection-error
                    :message (format nil "the helper refused the connection: ~A"
                                     (jget (jget reply "error") "message"))))
           (setf ready t)
           conn)
      (unless ready (close-wire conn "the hello failed")))))

(defmethod repl-connect ((backend python-backend) &key (host "127.0.0.1") port token)
  "Attach to a helper started by hand (python3 repl_server.py --port N --token T
--keep). TOKEN is the secret it was started with or printed."
  (check-type port (integer 1 65535))
  (check-type token string)
  (open-connection backend host port token))

;;; Spawning

(defun file-tail (path &optional (max 4000))
  "The last MAX characters of the file at PATH, or NIL."
  (when (and path (probe-file path))
    (let ((text (handler-case (uiop:read-file-string path :external-format :utf-8)
                  ((or stream-error file-error) () ""))))
      (subseq text (max 0 (- (length text) max))))))

(defun read-port-file (path)
  "→ (values port token) once the helper wrote them, else NIL."
  (when (probe-file path)
    (let ((parts (uiop:split-string
                  (string-trim '(#\Space #\Newline #\Return)
                               (handler-case (uiop:read-file-string path)
                                 ((or stream-error file-error) () "")))
                  :separator " ")))
      (when (= (length parts) 2)
        (let ((port (parse-integer (first parts) :junk-allowed t)))
          (when port (values port (second parts))))))))

(defun kill-process (process)
  "Force-kill PROCESS and its descendants, then reap it. Errors from a process
that already exited are dropped. → NIL"
  (handler-case
      (handler-bind ((process-protocol:process-group-error
                       (lambda (c)
                         (let ((restart (find-restart 'continue c)))
                           (when restart (invoke-restart restart))))))
        (process-protocol:kill process :force t :tree t))
    (process-protocol:process-error () nil))
  (reap-process process))

(defun reap-process (process &optional (seconds 5))
  "Wait up to SECONDS for PROCESS to exit, so it leaves no zombie. → NIL"
  (handler-case (process-protocol:wait process :timeout seconds)
    (process-protocol:process-error () nil))
  nil)

(defun remove-log-file (file &optional (seconds 5))
  "Delete FILE. Windows refuses while a dying helper (or the interpreter its
launcher started) still has it open, so retry for SECONDS. → true when gone"
  (loop with deadline = (+ (get-internal-real-time) (* seconds internal-time-units-per-second))
        do (unless (probe-file file) (return t))
           (handler-case (progn (delete-file file) (return t))
             (file-error ()
               (when (> (get-internal-real-time) deadline) (return nil))
               (sleep 0.1)))))

(defun temporary-file (stamp type)
  (merge-pathnames (format nil "repl-python-~A.~A" stamp type) (uiop:temporary-directory)))

(defmethod repl-spawn ((backend python-backend) &key command directory env (timeout 30))
  "Start COMMAND (default: the backend's) running the helper, wait TIMEOUT
seconds for its port and connect. The helper's own stdout and stderr go to
CONNECTION-LOG-FILE; the session's output is captured over the wire."
  (let* ((command (or command (backend-command backend)))
         (stamp (format nil "~36R" (random (expt 36 10) (make-random-state t))))
         (port-file (temporary-file stamp "port"))
         (log-file (temporary-file stamp "log")))
    (multiple-value-bind (program found) (find-program (first command))
      (unless found
        (error 'repl-spawn-error :message (format nil "cannot find ~A" (first command))))
      (let ((process
              (handler-case
                  (process-protocol:launch
                   (append (list program) (rest command)
                           (list (server-script) "--port-file" (uiop:native-namestring port-file)))
                   :output log-file :error :output :directory directory :env env
                   :process-group (and (process-protocol:supports-p :process-group) t))
                ;; SBCL's RUN-PROGRAM signals a SIMPLE-ERROR for a missing program
                ((or process-protocol:process-error file-error simple-error) (e)
                  (error 'repl-spawn-error :message (format nil "cannot run ~{~A~^ ~}" command)
                                           :cause e))))
            (connected nil))
        (flet ((fail (message &optional cause)
                 (error 'repl-spawn-error :message message :cause cause
                                          :log (file-tail log-file))))
          (unwind-protect
               (let ((deadline (deadline-after timeout)))
                 (loop
                   (multiple-value-bind (port token) (read-port-file port-file)
                     (when port
                       (return
                         (prog1 (handler-case
                                    (open-connection backend "127.0.0.1" port token
                                                     :process process :log-file log-file)
                                  (repl-connection-error (e)
                                    (fail "cannot connect to the helper" e)))
                           (setf connected t)))))
                   (unless (process-protocol:alive-p process)
                     (fail "Python exited before the helper was listening"))
                   (when (> (get-internal-real-time) deadline)
                     (fail (format nil "no helper port after ~D s" timeout)))
                   (sleep 0.02)))
            (uiop:delete-file-if-exists port-file)
            (unless connected
              (kill-process process)
              (uiop:delete-file-if-exists log-file))))))))

(defmethod repl-disconnect ((conn python-connection) &key kill)
  "Close CONN. A spawned helper exits when its client leaves; with KILL it is
killed with everything it started."
  (close-wire conn)
  (let ((process (connection-process conn)))
    (when process
      (if kill
          (kill-process process)
          (reap-process process))))
  (when (connection-log-file conn)
    (remove-log-file (connection-log-file conn)))
  conn)
