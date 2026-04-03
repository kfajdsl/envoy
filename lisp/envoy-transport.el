;;; envoy-transport.el --- UDS transport backend for Envoy -*- lexical-binding: t; -*-

;; Copyright (C) 2025 Envoy contributors

;;; Commentary:

;; Unix domain socket transport backend for the Envoy daemon.  Provides
;; the default `envoy-backend' used when `envoy-default-backend' is nil.
;;
;; This file also contains the length-prefixed frame codec shared by all
;; byte-stream transports (UDS, stdio, SSH tunnel, etc.).  Each wire
;; frame is:
;;
;;   u32be FRAME_LEN | i32be STREAM_ID | PAYLOAD
;;
;; where FRAME_LEN = 4 + len(PAYLOAD).

;;; Code:

(require 'cl-lib)
(require 'envoy)

;;;; Customization

(defgroup envoy-uds nil
  "UDS transport settings for Envoy."
  :group 'envoy
  :prefix "envoy-uds-")

(defcustom envoy-uds-binary-path "envoy"
  "Path to the Envoy daemon binary.
Can be an absolute path or a command name found on variable `exec-path'."
  :type 'string)

(defcustom envoy-uds-socket-directory nil
  "Directory for the daemon socket.
When nil, defaults to /tmp/envoy-<uid>/."
  :type '(choice (const :tag "Default (/tmp/envoy-<uid>/)" nil)
                 directory))

;;;; Frame codec (reusable by any byte-stream backend)

(defconst envoy-transport-max-frame-len (* 1024 1024)
  "Maximum frame payload accepted (matches Zig `default_max_frame_len').")

(defsubst envoy-transport--u32be-at (pos)
  "Read big-endian u32 from buffer position POS."
  (logior (ash (char-after pos) 24)
          (ash (char-after (+ pos 1)) 16)
          (ash (char-after (+ pos 2)) 8)
          (char-after (+ pos 3))))

(defsubst envoy-transport--i32be-at (pos)
  "Read big-endian i32 from buffer position POS."
  (let ((u (envoy-transport--u32be-at pos)))
    (if (>= u #x80000000) (- u #x100000000) u)))

(defun envoy-transport--encode-u32be (n)
  "Encode N as a 4-byte big-endian unibyte string."
  (unibyte-string (logand (ash n -24) #xff)
                  (logand (ash n -16) #xff)
                  (logand (ash n -8) #xff)
                  (logand n #xff)))

(defun envoy-transport--encode-i32be (n)
  "Encode signed N as a 4-byte big-endian unibyte string."
  (envoy-transport--encode-u32be
   (if (< n 0) (+ n #x100000000) n)))

(defun envoy-transport-encode-frame (stream-id payload)
  "Encode STREAM-ID and PAYLOAD into a wire frame (unibyte string)."
  (let ((frame-len (+ 4 (length payload))))
    (concat (envoy-transport--encode-u32be frame-len)
            (envoy-transport--encode-i32be stream-id)
            payload)))

(defun envoy-transport-drain-frames (recv-buffer on-frame)
  "Parse complete frames from RECV-BUFFER, calling ON-FRAME for each.
ON-FRAME is called as (ON-FRAME STREAM-ID PAYLOAD).  Consumed bytes
are removed from RECV-BUFFER; partial trailing data is preserved."
  (when (and recv-buffer (buffer-live-p recv-buffer))
    (with-current-buffer recv-buffer
      (let ((pos (point-min))
            (end (point-max)))
        (catch 'envoy--incomplete
          (while t
            (when (< (- end pos) 4)
              (throw 'envoy--incomplete nil))
            (let ((frame-len (envoy-transport--u32be-at pos)))
              (when (< frame-len 4)
                (error "Envoy transport: invalid frame length %d" frame-len))
              (when (> frame-len envoy-transport-max-frame-len)
                (error "Envoy transport: frame too large (%d bytes)" frame-len))
              (when (< (- end pos) (+ 4 frame-len))
                (throw 'envoy--incomplete nil))
              (let ((stream-id (envoy-transport--i32be-at (+ pos 4)))
                    (payload (buffer-substring-no-properties
                              (+ pos 8) (+ pos 4 frame-len))))
                (setq pos (+ pos 4 frame-len))
                (funcall on-frame stream-id payload)))))
        (when (> pos (point-min))
          (delete-region (point-min) pos))))))

;;;; UDS handle (opaque to envoy.el)

(cl-defstruct (envoy-uds--handle (:constructor envoy-uds--handle--create))
  "Internal state for a UDS transport connection."
  process
  recv-buffer
  on-frame
  on-disconnect)

;;;; UDS socket path

(defun envoy-uds-socket-path ()
  "Return the default daemon socket path for the current user."
  (expand-file-name
   "daemon.sock"
   (or envoy-uds-socket-directory
       (format "/tmp/envoy-%d" (user-uid)))))

;;;; UDS backend constructor

;;;###autoload
(defun envoy-uds-backend (&optional socket-path binary-path)
  "Create a UDS transport backend.
SOCKET-PATH defaults to `envoy-uds-socket-path'.
BINARY-PATH defaults to `envoy-uds-binary-path'."
  (let ((sock (or socket-path (envoy-uds-socket-path)))
        (bin (or binary-path envoy-uds-binary-path)))
    (envoy-backend--create
     :name "uds"
     :start (lambda (on-frame on-disconnect on-ready)
              (envoy-uds--start sock bin on-frame on-disconnect on-ready))
     :connect (lambda (on-frame on-disconnect on-ready)
                (envoy-uds--connect sock on-frame on-disconnect on-ready))
     :send #'envoy-uds--send
     :disconnect #'envoy-uds--disconnect
     :live-p #'envoy-uds--live-p)))

;;;; UDS operations

(defun envoy-uds--connect (socket-path on-frame on-disconnect on-ready)
  "Open a UDS connection to SOCKET-PATH.
Install ON-FRAME and ON-DISCONNECT callbacks, then call ON-READY
with the handle."
  (let* ((recv-buf (generate-new-buffer " *envoy-recv*"))
         (handle (envoy-uds--handle--create
                  :recv-buffer recv-buf
                  :on-frame on-frame
                  :on-disconnect on-disconnect))
         (proc (let ((inhibit-message t))
                 (make-network-process
                  :name "envoy-transport"
                  :family 'local
                  :service t
                  :remote socket-path
                  :coding 'binary
                  :filter #'envoy-uds--filter
                  :sentinel #'envoy-uds--sentinel
                  :noquery t))))
    (with-current-buffer recv-buf
      (set-buffer-multibyte nil))
    (setf (envoy-uds--handle-process handle) proc)
    (process-put proc 'envoy-uds-handle handle)
    (funcall on-ready handle)))

(defun envoy-uds--start (socket-path binary-path
                                     on-frame on-disconnect on-ready)
  "Start the daemon at BINARY-PATH, then connect to SOCKET-PATH.
ON-FRAME, ON-DISCONNECT, and ON-READY behave as in `envoy-uds--connect'."
  (let ((dir (file-name-directory socket-path)))
    (unless (file-directory-p dir)
      (make-directory dir t)
      (set-file-modes dir #o700))
    (if (file-exists-p socket-path)
        (envoy-uds--connect socket-path on-frame on-disconnect on-ready)
      (let ((proc (start-process
                   "envoy-daemon" " *envoy-daemon*"
                   binary-path "--socket" socket-path)))
        (set-process-query-on-exit-flag proc nil)
        (envoy-uds--connect-retry
         socket-path on-frame on-disconnect on-ready 0)))))

(defun envoy-uds--connect-retry (socket-path on-frame on-disconnect
                                             on-ready attempt)
  "Retry connecting to SOCKET-PATH up to 30 times at ATTEMPT.
ON-FRAME, ON-DISCONNECT, and ON-READY are forwarded to
`envoy-uds--connect'."
  (if (file-exists-p socket-path)
      (condition-case err
          (envoy-uds--connect socket-path on-frame on-disconnect on-ready)
        (file-error
         (if (< attempt 30)
             (run-with-timer 0.1 nil #'envoy-uds--connect-retry
                             socket-path on-frame on-disconnect
                             on-ready (1+ attempt))
           (signal (car err) (cdr err)))))
    (if (< attempt 30)
        (run-with-timer 0.1 nil #'envoy-uds--connect-retry
                        socket-path on-frame on-disconnect
                        on-ready (1+ attempt))
      (error "Timed out waiting for envoy daemon socket at %s"
             socket-path))))

(defun envoy-uds--send (handle stream-id payload)
  "Send STREAM-ID and PAYLOAD through HANDLE."
  (process-send-string
   (envoy-uds--handle-process handle)
   (envoy-transport-encode-frame stream-id payload)))

(defun envoy-uds--disconnect (handle)
  "Tear down HANDLE and release resources."
  (when handle
    (let ((proc (envoy-uds--handle-process handle)))
      (when (and proc (process-live-p proc))
        (delete-process proc)))
    (let ((buf (envoy-uds--handle-recv-buffer handle)))
      (when (and buf (buffer-live-p buf))
        (kill-buffer buf)))))

(defun envoy-uds--live-p (handle)
  "Non-nil if HANDLE has a live network process."
  (and handle
       (envoy-uds--handle-process handle)
       (process-live-p (envoy-uds--handle-process handle))))

;;;; UDS process filter / sentinel

(defun envoy-uds--filter (proc data)
  "Accumulate DATA from PROC and parse complete frames."
  (let ((handle (process-get proc 'envoy-uds-handle)))
    (when handle
      (let ((buf (envoy-uds--handle-recv-buffer handle)))
        (when (and buf (buffer-live-p buf))
          (with-current-buffer buf
            (goto-char (point-max))
            (insert data))
          (envoy-transport-drain-frames
           buf (envoy-uds--handle-on-frame handle)))))))

(defun envoy-uds--sentinel (proc _event)
  "Handle PROC state change on disconnect."
  (unless (process-live-p proc)
    (let ((handle (process-get proc 'envoy-uds-handle)))
      (when (and handle (envoy-uds--handle-on-disconnect handle))
        (funcall (envoy-uds--handle-on-disconnect handle))))))

(provide 'envoy-transport)
;;; envoy-transport.el ends here
