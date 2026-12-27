(in-package #:repl-backend-python)

;;; The wire to the helper (python/repl_server.py): one JSON object per line
;;; over a loopback socket. One reader thread routes replies by request id,
;;; keeps the debugger stack and queues events.

(defvar *json* (json-protocol:make-builtin-backend)
  "Our own JSON backend: nobody else's *JSON-BACKEND* changes the wire.")

(defclass python-debugger-state (debugger-state)
  ((id :initarg :id :reader debugger-state-id
       :documentation "The helper's id of the stop.")
   (kind :initarg :kind :reader debugger-state-kind
         :type (member :error :break :step)
         :documentation ":ERROR: post-mortem, the frames have finished. :BREAK and
:STEP: live, the code waits at a line and can be stepped."))
  (:documentation "A stop of a Python session."))

(defclass python-connection (session-connection)
  ((stream :initarg :stream :reader connection-stream)
   (host :initarg :host :initform "127.0.0.1" :reader connection-host)
   (port :initarg :port :initform nil :reader connection-port)
   (wire-lock :initform (bt2:make-lock :name "python repl wire") :reader wire-lock)
   (send-lock :initform (bt2:make-lock :name "python repl send") :reader send-lock)
   (cv :initform (bt2:make-condition-variable) :reader wire-cv)
   (next-id :initform 0 :accessor next-id)
   (pending :initform (make-hash-table) :reader pending
            :documentation "Request id → (:waiting) / (:abandoned) / (:done reply state).")
   (stops :initform '() :accessor connection-stops
          :documentation "Active PYTHON-DEBUGGER-STATEs, newest first.")
   (reader :initform nil :accessor reader-thread)
   (close-reason :initform nil :accessor close-reason)
   (released :initform nil :accessor released-p
             :documentation "True once the socket was shut down and closed.")
   (log-file :initarg :log-file :initform nil :accessor connection-log-file
             :documentation "Where a spawned helper's own stdout and stderr go."))
  (:documentation "A session with one Python process."))

(defmethod repl-concurrent-p ((conn python-connection))
  ;; replies come by id; the helper runs one request at a time and answers
  ;; threads and info while one runs (repl-protocol#60)
  t)

(defmethod print-object ((conn python-connection) stream)
  (print-unreadable-object (conn stream :type t)
    (format stream "~A:~A~:[~; closed~]" (connection-host conn) (connection-port conn)
            (session-closed-p conn))))

;;; JSON

(defun jget (object key)
  "Member KEY of decoded JSON OBJECT. A missing member, null and false are NIL."
  (when (hash-table-p object)
    (let ((value (gethash key object)))
      (if (eq value :null) nil value))))

(defun jlist (object key)
  "Array member KEY of OBJECT as a list."
  (coerce (or (jget object key) #()) 'list))

(defun opt (value)
  "VALUE for the wire: NIL is null, not false."
  (if (null value) :null value))

(defun encode-line (alist)
  (let ((json-protocol:*json-backend* *json*))
    (json-protocol:encode-to-octets alist)))

(defun decode-line (octets)
  (let ((json-protocol:*json-backend* *json*))
    (json-protocol:decode-octets octets)))

;;; Closing

(defmacro ignoring-wire-errors (&body body)
  "Run BODY; a connection that is already broken is not the caller's problem."
  `(handler-case (progn ,@body)
     ((or repl-error stream-error io-socket:io-socket-error io-socket:io-timeout
          usocket:socket-error #+sbcl sb-bsd-sockets:socket-error)
         () nil)))

(defun close-wire (conn &optional reason)
  "Mark CONN closed (REASON is kept for later errors), wake the waiters and
free the socket. Idempotent. → (values CONN closed), CLOSED true when this
call marked it closed."
  (let ((closed nil))
    (bt2:with-lock-held ((wire-lock conn))
      (unless (session-closed-p conn)
        (setf (session-closed-p conn) t
              (close-reason conn) (or reason "closed by client")
              closed t))
      (bt2:condition-broadcast (wire-cv conn)))
    (unless (bt2:with-lock-held ((wire-lock conn))
              (shiftf (released-p conn) t))
      ;; shut down first: the reader's blocking read returns, then free the fd
      (ignoring-wire-errors (io-socket:deadline-stream-shutdown (connection-stream conn)))
      (let ((reader (reader-thread conn)))
        (when (and reader (not (eq reader (bt2:current-thread))))
          (loop repeat 200
                while (bt2:thread-alive-p reader)
                do (sleep 0.01))))
      (ignoring-wire-errors (close (connection-stream conn) :abort t)))
    (values conn closed)))

;;; Sending

(defun send-message (conn alist)
  "Write ALIST as one JSON line. A failed write ends the connection."
  (when (session-closed-p conn)
    (error 'repl-connection-error :message (or (close-reason conn) "connection is closed")))
  (let* ((octets (encode-line alist))
         (failure
           (bt2:with-lock-held ((send-lock conn))
             (handler-case
                 (let ((stream (connection-stream conn)))
                   (write-sequence octets stream)
                   (write-byte 10 stream)
                   (finish-output stream)
                   nil)
               (io-socket:io-timeout (e)
                 (list "write timed out: the Python process stopped reading" e))
               ((or io-socket:io-socket-error stream-error) (e)
                 (list "write failed" e))))))
    (when failure
      (destructuring-bind (message cause) failure
        ;; a line may be cut short: nothing more can be sent on this wire.
        ;; 0.2.0: the process stopped reading: tell the listener (once)
        (when (nth-value 1 (close-wire conn message))
          (notify-listener conn :closed message))
        (error 'repl-connection-error :message message :cause cause)))))

(defun post (conn op arguments &key (wait t))
  "Send request OP with ARGUMENTS (an alist of JSON members). → its id.
With WAIT the reply is kept for AWAIT; without, it is dropped."
  (let ((id (bt2:with-lock-held ((wire-lock conn))
              (let ((id (incf (next-id conn))))
                (when wait (setf (gethash id (pending conn)) (list :waiting)))
                id)))
        (sent nil))
    (unwind-protect
         (progn (send-message conn (list* (cons "id" id) (cons "op" op) arguments))
                (setf sent t)
                id)
      (unless sent
        (bt2:with-lock-held ((wire-lock conn))
          (remhash id (pending conn)))))))

;;; Waiting

(defun deadline-after (seconds)
  (and seconds (+ (get-internal-real-time) (* seconds internal-time-units-per-second))))

(defun await-loop (conn id timeout)
  (let ((deadline (deadline-after timeout)))
    (loop
      (multiple-value-bind (status reply state)
          (bt2:with-lock-held ((wire-lock conn))
            (loop
              (let ((cell (gethash id (pending conn))))
                (cond ((eq (first cell) :done)
                       (remhash id (pending conn))
                       (return (values :done (second cell) (third cell))))
                      ((session-closed-p conn)
                       (return (values :closed (close-reason conn))))
                      ((and deadline (>= (get-internal-real-time) deadline))
                       (return :timeout))
                      (t (bt2:condition-wait
                          (wire-cv conn) (wire-lock conn)
                          :timeout (if deadline
                                       (max 0.01 (/ (- deadline (get-internal-real-time))
                                                    internal-time-units-per-second))
                                       1)))))))
        (ecase status
          (:done (return (values reply state)))
          (:closed (error 'repl-connection-error :message (or reply "connection closed")))
          (:timeout
           (restart-case (error 'repl-timeout :seconds timeout :request id)
             (keep-waiting ()
               :report "Keep waiting for the reply"
               (setf deadline (deadline-after timeout)))
             (interrupt ()
               :report "Interrupt the Python process"
               (post conn "interrupt" '() :wait nil)
               (setf deadline (deadline-after timeout))))))))))

(defun await (conn id timeout)
  "Wait for the reply to request ID. → (values reply state): the decoded JSON
object, and the DEBUGGER-STATE when the reply is a stop. A caller that leaves
without the reply (a REPL-TIMEOUT handler unwound) abandons the request: its
late reply is dropped, though a stop in it still joins the debugger stack."
  (let ((finished nil))
    (unwind-protect
         (multiple-value-prog1 (await-loop conn id timeout)
           (setf finished t))
      (unless finished
        (bt2:with-lock-held ((wire-lock conn))
          (if (eq (first (gethash id (pending conn))) :waiting)
              (setf (gethash id (pending conn)) (list :abandoned))
              (remhash id (pending conn))))))))

(defun request (conn op arguments &key (timeout *repl-timeout*))
  "Send OP and wait. → (values reply state)."
  (await conn (post conn op arguments) timeout))

;;; Reader thread

(defun read-line-octets (stream)
  "Octets up to the next newline, or NIL at end of file."
  (let ((line (make-array 256 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (loop
      (let ((byte (read-byte stream nil nil)))
        (cond ((null byte) (return nil))
              ((= byte 10) (return line))
              (t (vector-push-extend byte line)))))))

(defun find-stop (conn key value)
  "The active stop whose KEY (a reader) gives VALUE, or NIL."
  (bt2:with-lock-held ((wire-lock conn))
    (find value (connection-stops conn) :key key)))

(defun enter-stop (conn state)
  (bt2:with-lock-held ((wire-lock conn))
    (push state (connection-stops conn)))
  (session-enter-debugger conn state))

(defun leave-stop (conn state)
  (bt2:with-lock-held ((wire-lock conn))
    (setf (connection-stops conn) (remove state (connection-stops conn))))
  (session-leave-debugger conn state))

(defun stop-kind (name)
  (cond ((equal name "break") :break)
        ((equal name "step") :step)
        (t :error)))

(defun parse-frames (frames)
  (map 'list (lambda (frame)
               (make-instance 'frame-info :index (jget frame "index")
                                          :description (jget frame "description")))
       frames))

(defun parse-debugger-state (debug request-id output)
  (make-instance 'python-debugger-state
                 :id (jget debug "id")
                 :kind (stop-kind (jget debug "kind"))
                 :request-id request-id
                 :continuations (list request-id)
                 :thread (jget debug "thread")
                 :level (jget debug "level")
                 :condition (jget debug "condition")
                 :condition-type (jget debug "type")
                 :output output
                 :restarts (loop for restart in (jlist debug "restarts")
                                 for i from 0
                                 collect (make-instance 'restart-info
                                                        :index i
                                                        :name (elt restart 0)
                                                        :description (elt restart 1)))
                 :frames (parse-frames (jget debug "frames"))))

(defun dispatch-event (conn event message)
  (cond ((equal event "output")
         (session-note-output conn (or (jget message "text") "")))
        ((equal event "trace")
         (session-note-event conn :trace (or (jget message "text") "")))
        ((equal event "closed")
         (dolist (id (jlist message "stops"))
           (let ((state (find-stop conn #'debugger-state-id id)))
             (when state (leave-stop conn state)))))
        (t (session-note-event conn :helper (or (jget message "message") event)))))

(defun dispatch-reply (conn id message)
  (let* ((debug (jget message "debug"))
         ;; what the run wrote before it stopped
         (output (or (jget message "output") ""))
         (state (and debug (parse-debugger-state debug id output))))
    (when state
      (session-note-output conn output)
      (enter-stop conn state))
    (let ((late nil))
      (bt2:with-lock-held ((wire-lock conn))
        (if (eq (first (gethash id (pending conn))) :waiting)
            (setf (gethash id (pending conn)) (list :done message state))
            (progn (setf late (eq (first (gethash id (pending conn))) :abandoned))
              (remhash id (pending conn))))
        (bt2:condition-broadcast (wire-cv conn)))
      ;; nobody takes an abandoned run's result: keep at least its output
      (when (and late (not state))
        (session-note-output conn (or (jget (jget message "result") "output") ""))))))

(defun dispatch (conn message)
  (let ((event (jget message "event"))
        (id (jget message "id")))
    (cond (event (dispatch-event conn event message))
          ((integerp id) (dispatch-reply conn id message)))))

(defun reader-loop (conn)
  ;; Thread boundary: any failure here (closed socket, bad line) ends the
  ;; connection and reaches the waiters through CLOSE-REASON.
  (let* ((reason (handler-case
                     (loop for line = (read-line-octets (connection-stream conn))
                           while line
                           do (dispatch conn (decode-line line))
                           finally (return "the Python process closed the connection"))
                   (error (e) (princ-to-string e))))
         ;; true unless REPL-DISCONNECT (or a failed write) closed it first
         (peer (nth-value 1 (close-wire conn reason))))
    ;; the stops went with the process
    (dolist (state (bt2:with-lock-held ((wire-lock conn))
                     (copy-list (connection-stops conn))))
      (leave-stop conn state))
    ;; 0.2.0: the process ended the connection: :CLOSED once (repl-protocol
    ;; 0.6.0); a client close sends none
    (when peer
      (notify-listener conn :closed reason))))

;;; Replies → values and conditions

(defun reply-error (conn error &optional state)
  "Signal the condition for an \"error\" reply."
  (let ((kind (jget error "kind"))
        (message (jget error "message")))
    (cond ((equal kind "not-in-debugger")
           ;; the helper no longer has STATE's stop
           (when state (leave-stop conn state))
           (error 'repl-not-in-debugger))
          ((equal kind "invalid-restart")
           (error 'repl-invalid-restart :index (jget error "index") :count (jget error "count")))
          ((equal kind "protocol")
           (error 'repl-protocol-error :message message))
          (t (error 'repl-remote-error :reason message)))))

(defun json-location (object)
  (make-instance 'source-location :file (jget object "file")
                                  :line (jget object "line")
                                  :snippet (jget object "snippet")))

(defun parse-compile-result (compile)
  (make-instance 'compile-result
                 :success (and (jget compile "success") t)
                 :duration (jget compile "duration")
                 :loaded (and (jget compile "loaded") t)
                 :notes (loop for note in (jlist compile "notes")
                              collect (make-instance
                                       'compiler-note
                                       :severity (if (equal (jget note "severity") "error")
                                                     :error
                                                     :warning)
                                       :message (jget note "message")
                                       :location (json-location note)))))

(defun parse-result (conn result)
  "EVAL-RESULT, or COMPILE-RESULT for a compile (its output goes to the session's)."
  (let ((compile (jget result "compile"))
        (output (or (jget result "output") "")))
    (cond (compile
           (session-note-output conn output)
           (parse-compile-result compile))
          (t (make-instance 'eval-result
                            :values (jlist result "values")
                            :output output
                            :id (jget result "id")
                            :aborted (and (jget result "aborted") t)
                            :reason (jget result "reason"))))))

(defun run (conn op arguments &key (timeout *repl-timeout*) state)
  "A request that runs code. → EVAL-RESULT, COMPILE-RESULT, or the
DEBUGGER-STATE it stopped in. STATE is the stop the request resumes, if any."
  (multiple-value-bind (reply stop) (request conn op arguments :timeout timeout)
    (cond (stop stop)
          ((jget reply "error") (reply-error conn (jget reply "error") state))
          ((jget reply "result") (parse-result conn (jget reply "result")))
          (t (error 'repl-protocol-error :message "a reply without a result")))))

(defun ask (conn op arguments &key (timeout *repl-timeout*) state)
  "A request with a plain answer. → the decoded value (NIL for null)."
  (let ((reply (request conn op arguments :timeout timeout)))
    (if (jget reply "error")
        (reply-error conn (jget reply "error") state)
        (jget reply "value"))))
