;;; envoy.el --- Emacs client for the Envoy daemon -*- lexical-binding: t; -*-

;; Copyright (C) 2025 Envoy contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (msgpack "0") (futur "1.0"))
;; Keywords: processes tools
;; URL: https://github.com/envoy

;;; Commentary:

;; Minimal Emacs-side core for the Envoy daemon.
;;
;; The public API is intentionally small:
;;
;;   envoy-start, envoy-connect      return a futur<conn>
;;   envoy-disconnect                tear down a connection
;;   envoy-request                   send a control message, return futur<value>
;;   envoy-send                      push raw bytes on a logical stream
;;   envoy-set-stream-handler        attach a handler for incoming stream data
;;   envoy-remove-stream-handler     detach it
;;   envoy-alloc-stream-id           allocate a positive client stream id
;;   envoy-ack-stream                acknowledge a stream before payload flow
;;
;; All public functions take an explicit connection as their first
;; argument (where applicable).  This library owns no global or
;; buffer-local state -- callers decide how to store connections.
;;
;; The transport layer is pluggable via `envoy-backend'.  The default
;; is a Unix domain socket backend from `envoy-transport', loaded
;; lazily on first use.

;;; Code:

(require 'cl-lib)
(require 'msgpack)
(require 'futur)

(define-error 'envoy-error "Envoy error")

;;;; Backend API

(cl-defstruct (envoy-backend (:constructor envoy-backend--create))
  "Transport backend for the Envoy daemon.

Slots:
  NAME       -- string identifying the backend
  START      -- (lambda (on-frame on-disconnect on-ready))
                Start the daemon and connect.  Call ON-READY with the
                opaque handle once the transport is established.
  CONNECT    -- (lambda (on-frame on-disconnect on-ready))
                Connect to an already-running daemon.
  SEND       -- (lambda (handle stream-id payload))
                Send a frame.
  DISCONNECT -- (lambda (handle))
                Tear down the transport.
  LIVE-P     -- (lambda (handle) -> bool)
                Non-nil if the transport is still connected."
  name start connect send disconnect live-p)

;;;; Customization

(defgroup envoy nil
  "Envoy remote daemon client."
  :group 'processes
  :prefix "envoy-")

(defcustom envoy-default-backend nil
  "Transport backend used when none is passed explicitly.
When nil, a UDS backend with default settings is created on first use
by loading `envoy-transport'."
  :type '(choice (const :tag "Default (UDS)" nil)
                 (sexp :tag "Backend struct")))

(defcustom envoy-binaries-directory nil
  "Directory of Envoy executables, one per target, named `envoy-<target>'.
Each <target> matches the Zig install triple (e.g. `aarch64-darwin',
`x86_64-linux-musl').  Which file to use for a connection is decided by the
transport."
  :type '(choice (const :tag "Unset" nil) directory))

;;;; Connection struct

(cl-defstruct (envoy-connection (:constructor envoy-connection--create))
  "Client connection to an Envoy daemon."
  backend                                 ; envoy-backend
  handle                                  ; opaque, backend-specific
  (state 'disconnected)                   ; disconnected | connected | ready
  (request-counter 0)                     ; monotonic request id
  (pending (make-hash-table :test 'eql))  ; request-id → futur
  (stream-handlers (make-hash-table :test 'eql)) ; stream-id → handler
  (next-stream-id 0)                      ; allocator (cl-incf yields 1, 2, …)
  server-info                             ; plist from hello_ok
  ready-futur                             ; futur delivered on hello_ok
  on-event)                               ; (lambda (event-type &rest args))

;;;; Backend resolution

(defun envoy--resolve-backend (&optional backend)
  "Return BACKEND, or the default, or a freshly created UDS backend."
  (or backend
      envoy-default-backend
      (progn
        (require 'envoy-transport)
        (envoy-uds-backend))))

;;;; Connection lifecycle

(defun envoy--begin-connection (backend initiate-fn on-event ready-futur)
  "Create a connection on BACKEND via INITIATE-FN.
ON-EVENT is installed for push notifications.  READY-FUTUR is
delivered with the connection once the handshake completes.
Return the connection."
  (let ((conn (envoy-connection--create
               :backend backend
               :on-event on-event
               :ready-futur ready-futur)))
    (funcall initiate-fn
             ;; on-frame
             (lambda (stream-id payload)
               (envoy--handle-frame conn stream-id payload))
             ;; on-disconnect
             (lambda ()
               (envoy--handle-disconnect conn))
             ;; on-ready (transport up, begin handshake)
             (lambda (handle)
               (setf (envoy-connection-handle conn) handle)
               (setf (envoy-connection-state conn) 'connected)
               (envoy--send-control conn (list "hello" "emacs-envoy"))))
    conn))

;;;###autoload
(cl-defun envoy-start (&key backend on-event)
  "Start the Envoy daemon and connect.
Return a futur that resolves to the connection once the handshake
completes.  BACKEND defaults to `envoy-default-backend' or a UDS
backend.  ON-EVENT receives push notifications as (EVENT &rest ARGS)."
  (let ((be (envoy--resolve-backend backend)))
    (futur-new
     (lambda (f)
       (envoy--begin-connection be (envoy-backend-start be) on-event f)
       nil))))

;;;###autoload
(cl-defun envoy-connect (&key backend on-event)
  "Connect to a running Envoy daemon.
Return a futur that resolves to the connection once the handshake
completes.  BACKEND defaults to `envoy-default-backend' or a UDS
backend.  ON-EVENT receives push notifications as (EVENT &rest ARGS)."
  (let ((be (envoy--resolve-backend backend)))
    (futur-new
     (lambda (f)
       (envoy--begin-connection be (envoy-backend-connect be) on-event f)
       nil))))

(defun envoy-disconnect (conn)
  "Disconnect CONN from the Envoy daemon.
All pending request futurs are failed with an `envoy-error'."
  (let ((backend (envoy-connection-backend conn))
        (handle (envoy-connection-handle conn)))
    (when (and backend handle)
      (funcall (envoy-backend-disconnect backend) handle)))
  (envoy--cleanup conn))

(defun envoy-connection-live-p (conn)
  "Non-nil if CONN has an active transport."
  (and conn
       (envoy-connection-backend conn)
       (envoy-connection-handle conn)
       (funcall (envoy-backend-live-p (envoy-connection-backend conn))
                (envoy-connection-handle conn))))

;;;; Generic request

(defun envoy-request (conn type &rest args)
  "Send a control request on CONN and return a futur for the response.
TYPE is the message type string (e.g. \"ping\", \"load_chunk\").
ARGS are the remaining fields placed after the auto-generated
request id."
  (let ((rid (envoy--next-id conn)))
    (futur-new
     (lambda (f)
       (puthash rid f (envoy-connection-pending conn))
       (envoy--send-control conn (cons type (cons rid args)))
       nil))))

;;;; Streams

(defun envoy-send (conn stream-id data)
  "Send raw DATA bytes on STREAM-ID through CONN."
  (funcall (envoy-backend-send (envoy-connection-backend conn))
           (envoy-connection-handle conn) stream-id data))

(defun envoy-alloc-stream-id (conn)
  "Allocate and return a fresh positive client stream id on CONN."
  (cl-incf (envoy-connection-next-stream-id conn)))

(defun envoy-ack-stream (conn stream-id)
  "Acknowledge STREAM-ID on CONN and return a futur for the ACK response."
  (envoy-request conn "ack_stream" stream-id))

(defun envoy-set-stream-handler (conn stream-id handler)
  "Register HANDLER for incoming data on STREAM-ID of CONN.
HANDLER is called as (HANDLER STREAM-ID DATA) with a unibyte payload."
  (puthash stream-id handler
           (envoy-connection-stream-handlers conn)))

(defun envoy-remove-stream-handler (conn stream-id)
  "Remove the handler for STREAM-ID on CONN."
  (remhash stream-id
           (envoy-connection-stream-handlers conn)))

;;;; Internals

(defun envoy--next-id (conn)
  "Allocate and return the next request id for CONN."
  (cl-incf (envoy-connection-request-counter conn)))

(defun envoy--send-control (conn value)
  "Encode VALUE as MessagePack and send on stream 0 of CONN."
  (funcall (envoy-backend-send (envoy-connection-backend conn))
           (envoy-connection-handle conn)
           0 (msgpack-encode value)))

(defun envoy--deliver (conn rid value)
  "Resolve the pending futur for RID on CONN with VALUE."
  (let ((f (gethash rid (envoy-connection-pending conn))))
    (remhash rid (envoy-connection-pending conn))
    (when f (futur-deliver-value f value))))

(defun envoy--deliver-error (conn rid message)
  "Fail the pending futur for RID on CONN with MESSAGE."
  (let ((f (gethash rid (envoy-connection-pending conn))))
    (remhash rid (envoy-connection-pending conn))
    (when f (futur-deliver-failure f (list 'envoy-error message)))))

(defun envoy--cleanup (conn)
  "Reset CONN, failing all pending futurs."
  (maphash (lambda (_rid f)
             (futur-deliver-failure f '(envoy-error "Disconnected")))
           (envoy-connection-pending conn))
  (clrhash (envoy-connection-pending conn))
  (clrhash (envoy-connection-stream-handlers conn))
  (when (envoy-connection-ready-futur conn)
    (futur-deliver-failure (envoy-connection-ready-futur conn)
                           '(envoy-error "Disconnected"))
    (setf (envoy-connection-ready-futur conn) nil))
  (setf (envoy-connection-state conn) 'disconnected)
  (setf (envoy-connection-handle conn) nil))

(defun envoy--emit (conn event &rest args)
  "Call CONN's on-event handler with EVENT and ARGS if set."
  (when (envoy-connection-on-event conn)
    (apply (envoy-connection-on-event conn) event args)))

;;;; Frame dispatch

(defun envoy--handle-frame (conn stream-id payload)
  "Route STREAM-ID and PAYLOAD on CONN to the appropriate handler."
  (if (= stream-id 0)
      (envoy--handle-control conn (msgpack-read-from-string payload))
    (let ((handler (gethash stream-id
                            (envoy-connection-stream-handlers conn))))
      (when handler
        (funcall handler stream-id payload)))))

(defun envoy--handle-control (conn msg)
  "Dispatch a decoded control MSG on CONN."
  (pcase msg
    (`("hello_ok" ,name ,version)
     (setf (envoy-connection-server-info conn)
           (list :name name :version version))
     (setf (envoy-connection-state conn) 'ready)
     (let ((f (envoy-connection-ready-futur conn)))
       (setf (envoy-connection-ready-futur conn) nil)
       (when f (futur-deliver-value f conn))))

    (`("pong" ,rid)                (envoy--deliver conn rid t))
    (`("ok" ,rid ,val)             (envoy--deliver conn rid val))
    (`("lua_result" ,rid ,val)     (envoy--deliver conn rid val))
    (`("processes" ,rid ,val)      (envoy--deliver conn rid val))
    (`("process_created" ,rid ,id) (envoy--deliver conn rid id))

    (`("stream_opened" ,rid ,sid ,pid)
     (envoy--deliver conn rid (list sid pid)))

    (`("error" ,rid ,message)
     (if rid
         (envoy--deliver-error conn rid message)
       (message "envoy error: %s" message)))

    (`("stream_closed" ,sid ,reason)
     (remhash sid (envoy-connection-stream-handlers conn))
     (envoy--emit conn 'stream-closed sid reason))

    (`("process_exited" ,pid ,status)
     (envoy--emit conn 'process-exited pid status))

    (_ (message "envoy: unhandled control message %S" (car-safe msg)))))

(defun envoy--handle-disconnect (conn)
  "Clean up CONN after the transport drops."
  (envoy--cleanup conn)
  (message "envoy: disconnected"))

(provide 'envoy)
;;; envoy.el ends here
