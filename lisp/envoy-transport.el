;;; envoy-transport.el --- UDS transport backends for Envoy -*- lexical-binding: t; -*-

;; Copyright (C) 2025 Envoy contributors

;;; Commentary:

;; Unix domain socket transport backends for the Envoy daemon.  Provides
;; the default local `envoy-backend' used when `envoy-default-backend' is nil,
;; plus an SSH-forwarded UDS backend for remote daemons.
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

(defcustom envoy-uds-socket-directory nil
  "Directory for the daemon socket.
When nil, defaults to /tmp/envoy-<uid>/."
  :type '(choice (const :tag "Default (/tmp/envoy-<uid>/)" nil)
                 directory))

(defgroup envoy-ssh nil
  "SSH-backed UDS transport settings for Envoy."
  :group 'envoy
  :prefix "envoy-ssh-")

(defcustom envoy-ssh-program "ssh"
  "SSH program used by `envoy-ssh-uds-backend'."
  :type 'string)

(defcustom envoy-ssh-extra-args nil
  "Additional arguments appended to SSH invocations."
  :type '(repeat string))

(defcustom envoy-ssh-connect-attempts 50
  "Maximum number of connect retries for SSH-backed UDS tunnels."
  :type 'integer)

(defcustom envoy-ssh-connect-delay 0.1
  "Delay in seconds between SSH-backed UDS connect retries."
  :type 'number)

(defcustom envoy-ssh-bootstrap-attempt 10
  "Retry attempt at which `envoy-start' triggers remote SSH daemon bootstrap."
  :type 'integer)

(defcustom envoy-ssh-remote-binary "envoy"
  "Remote Envoy binary used by `envoy-ssh-uds-backend' when starting a daemon."
  :type 'string)

(defcustom envoy-ssh-remote-socket-template "/tmp/envoy-%s/daemon.sock"
  "Default remote socket template used by `envoy-ssh-uds-backend'.
The `%s' placeholder is replaced with the SSH user name when provided,
or `default' otherwise."
  :type 'string)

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

(cl-defstruct (envoy-ssh-uds--handle (:constructor envoy-ssh-uds--handle--create))
  "Internal state for an SSH-forwarded UDS transport connection."
  ssh-process
  ssh-buffer
  uds-handle
  local-socket
  socket-dir
  on-disconnect
  disconnecting)

;;;; UDS socket path

(defun envoy-uds-socket-path ()
  "Return the default daemon socket path for the current user."
  (expand-file-name
   "daemon.sock"
   (or envoy-uds-socket-directory
       (format "/tmp/envoy-%d" (user-uid)))))

(defun envoy-ssh--default-remote-socket-path (user)
  "Return the default remote Envoy socket path for USER."
  (format envoy-ssh-remote-socket-template (or user "default")))

(defun envoy-ssh--target (host user)
  "Return the SSH target string for HOST and USER."
  (if user
      (format "%s@%s" user host)
    host))

(defun envoy-ssh--command-prefix (program host user port extra-args)
  "Return the SSH command prefix for PROGRAM and target settings."
  (append (list program)
          (when port (list "-p" (format "%s" port)))
          extra-args
          (list (envoy-ssh--target host user))))

(defun envoy-ssh--tunnel-command (program host user port extra-args local-socket remote-socket)
  "Return the SSH command list for a local UDS forward."
  (append
   (envoy-ssh--command-prefix program host user port extra-args)
   (list "-N"
         "-o" "ExitOnForwardFailure=yes"
         "-o" "StreamLocalBindUnlink=yes"
         "-L" (format "%s:%s" local-socket remote-socket))))

(defun envoy-ssh--remote-start-command (program host user port extra-args remote-binary remote-socket)
  "Return the SSH command list for starting a remote Envoy daemon."
  (let* ((sock-dir (file-name-directory remote-socket))
         (shell-command
          (format "if [ ! -S %s ]; then mkdir -p %s && nohup %s --socket %s </dev/null >/dev/null 2>&1 & fi"
                  (shell-quote-argument remote-socket)
                  (shell-quote-argument sock-dir)
                  (shell-quote-argument remote-binary)
                  (shell-quote-argument remote-socket))))
    (append
     (envoy-ssh--command-prefix program host user port extra-args)
     (list "--" "/bin/sh" "-lc" shell-command))))

(defun envoy-ssh-uds--bootstrap-sentinel (proc _event)
  "Clean up the bootstrap buffer for PROC once the helper exits."
  (unless (process-live-p proc)
    (let ((buf (process-buffer proc)))
      (when (and buf (buffer-live-p buf))
        (kill-buffer buf)))))

(defun envoy-ssh-uds--start-bootstrap (ssh-program host user port ssh-args remote-binary remote-socket)
  "Launch a short-lived SSH helper that ensures a remote Envoy daemon exists."
  (make-process
   :name "envoy-ssh-bootstrap"
   :buffer (generate-new-buffer " *envoy-ssh-bootstrap*")
   :command (envoy-ssh--remote-start-command
             ssh-program host user port ssh-args remote-binary remote-socket)
   :noquery t
   :sentinel #'envoy-ssh-uds--bootstrap-sentinel))

;;;; Local UDS: binary target and path (daemon runs on this machine)

(defun envoy-uds--system-arch-slug ()
  "Return CPU arch token matching Zig's @tagName (e.g. aarch64, x86_64)."
  (let ((cfg (downcase system-configuration)))
    (cond
     ((string-match-p "aarch64\\|arm64" cfg) "aarch64")
     ((string-match-p "x86_64\\|amd64" cfg) "x86_64")
     (t (error "Envoy UDS: unsupported host architecture in system-configuration %S"
               system-configuration)))))

(defun envoy-uds--local-daemon-target ()
  "Return the <target> suffix for a daemon on this host (Zig-style names)."
  (pcase system-type
    ('darwin (concat (envoy-uds--system-arch-slug) "-darwin"))
    ('gnu/linux
     (concat (envoy-uds--system-arch-slug) "-linux-"
             (if (string-match-p "musl" (downcase system-configuration))
                 "musl"
               "gnu")))
    (_ (error "Envoy UDS: unsupported system-type %S for local daemon" system-type))))

(defun envoy-uds--binary-path ()
  "Absolute path to `envoy-<target>' under `envoy-binaries-directory'.
For this transport the daemon is local, so <target> is `envoy-uds--local-daemon-target'.
Signals `user-error' if the directory is unset or the file is missing."
  (unless envoy-binaries-directory
    (user-error
     "Set `envoy-binaries-directory' to the directory containing envoy-<target>"))
  (let* ((dir (file-name-as-directory (expand-file-name envoy-binaries-directory)))
         (target (envoy-uds--local-daemon-target))
         (path (expand-file-name (concat "envoy-" target) dir)))
    (unless (file-executable-p path)
      (user-error
       "Envoy binary not found or not executable: %s (expected target %s)"
       path target))
    path))

;;;; UDS backend constructor

;;;###autoload
(defun envoy-uds-backend (&optional socket-path)
  "Create a UDS transport backend.
SOCKET-PATH defaults to `envoy-uds-socket-path'.
When starting the daemon, this transport picks the executable under
`envoy-binaries-directory' for the machine where the socket lives (local UDS:
this host's Zig-style target triple)."
  (let ((sock (or socket-path (envoy-uds-socket-path))))
    (envoy-backend--create
     :name "uds"
     :start (lambda (on-frame on-disconnect on-ready)
              (envoy-uds--start sock on-frame on-disconnect on-ready))
     :connect (lambda (on-frame on-disconnect on-ready)
                (envoy-uds--connect sock on-frame on-disconnect on-ready))
     :send #'envoy-uds--send
     :disconnect #'envoy-uds--disconnect
     :live-p #'envoy-uds--live-p)))

;;;###autoload
(cl-defun envoy-ssh-uds-backend (&key host user port remote-socket-path remote-binary
                                      local-socket-path ssh-program ssh-args)
  "Create an SSH-forwarded UDS backend for a remote Envoy daemon.
HOST is required.  USER and PORT configure the SSH target.
REMOTE-SOCKET-PATH defaults to `envoy-ssh-remote-socket-template'.
REMOTE-BINARY defaults to `envoy-ssh-remote-binary'.  LOCAL-SOCKET-PATH
defaults to a temporary socket under a fresh temp directory.  SSH-PROGRAM
and SSH-ARGS override `envoy-ssh-program' and `envoy-ssh-extra-args'."
  (unless host
    (user-error "envoy-ssh-uds-backend requires :host"))
  (let ((program (or ssh-program envoy-ssh-program))
        (extra-args (or ssh-args envoy-ssh-extra-args))
        (remote-sock (or remote-socket-path
                         (envoy-ssh--default-remote-socket-path user)))
        (binary (or remote-binary envoy-ssh-remote-binary))
        (local-sock local-socket-path))
    (envoy-backend--create
     :name "ssh-uds"
     :start (lambda (on-frame on-disconnect on-ready)
              (envoy-ssh-uds--start
               host user port remote-sock binary local-sock program extra-args
               on-frame on-disconnect on-ready))
     :connect (lambda (on-frame on-disconnect on-ready)
                (envoy-ssh-uds--connect
                 host user port remote-sock local-sock program extra-args
                 on-frame on-disconnect on-ready))
     :send #'envoy-ssh-uds--send
     :disconnect #'envoy-ssh-uds--disconnect
     :live-p #'envoy-ssh-uds--live-p)))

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

(defun envoy-uds--start (socket-path on-frame on-disconnect on-ready)
  "Start the daemon, then connect to SOCKET-PATH.
The executable is `envoy-uds--binary-path' (local UDS → local target).
ON-FRAME, ON-DISCONNECT, and ON-READY behave as in `envoy-uds--connect'."
  (let ((dir (file-name-directory socket-path))
        (binary-path (envoy-uds--binary-path)))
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

;;;; SSH-forwarded UDS backend

(defun envoy-ssh-uds--connect (host user port remote-socket local-socket-path
                                    ssh-program ssh-args on-frame on-disconnect on-ready)
  "Connect to a remote Envoy daemon over an SSH-forwarded UDS."
  (let* ((socket-dir (unless local-socket-path
                       (make-temp-file "envoy-ssh-" t)))
         (local-socket (or local-socket-path
                           (expand-file-name "daemon.sock" socket-dir)))
         (ssh-buffer (generate-new-buffer " *envoy-ssh*"))
         (handle (envoy-ssh-uds--handle--create
                  :ssh-buffer ssh-buffer
                  :local-socket local-socket
                  :socket-dir socket-dir
                  :on-disconnect on-disconnect))
         (proc (make-process
                :name "envoy-ssh-tunnel"
                :buffer ssh-buffer
                :command (envoy-ssh--tunnel-command
                          ssh-program host user port ssh-args local-socket remote-socket)
                :noquery t
                :sentinel #'envoy-ssh-uds--sentinel)))
    (process-put proc 'envoy-ssh-uds-handle handle)
    (setf (envoy-ssh-uds--handle-ssh-process handle) proc)
    (envoy-ssh-uds--connect-retry handle on-frame on-ready 0)))

(defun envoy-ssh-uds--start (host user port remote-socket remote-binary local-socket-path
                                  ssh-program ssh-args on-frame on-disconnect on-ready)
  "Start a remote Envoy daemon if needed, then connect over SSH-forwarded UDS."
  (let* ((socket-dir (unless local-socket-path
                       (make-temp-file "envoy-ssh-" t)))
         (local-socket (or local-socket-path
                           (expand-file-name "daemon.sock" socket-dir)))
         (ssh-buffer (generate-new-buffer " *envoy-ssh*"))
         (handle (envoy-ssh-uds--handle--create
                  :ssh-buffer ssh-buffer
                  :local-socket local-socket
                  :socket-dir socket-dir
                  :on-disconnect on-disconnect))
         (proc (make-process
                :name "envoy-ssh-tunnel"
                :buffer ssh-buffer
                :command (envoy-ssh--tunnel-command
                          ssh-program host user port ssh-args local-socket remote-socket)
                :noquery t
                :sentinel #'envoy-ssh-uds--sentinel)))
    (process-put proc 'envoy-ssh-uds-handle handle)
    (setf (envoy-ssh-uds--handle-ssh-process handle) proc)
    (envoy-ssh-uds--connect-retry
     handle on-frame on-ready 0
     (lambda ()
       (envoy-ssh-uds--start-bootstrap
        ssh-program host user port ssh-args remote-binary remote-socket)))))

(defun envoy-ssh-uds--connect-retry (handle on-frame on-ready attempt &optional bootstrap-fn bootstrapped-p)
  "Retry SSH-forwarded UDS connection for HANDLE."
  (when (and (not (envoy-ssh-uds--handle-disconnecting handle))
             (file-exists-p (envoy-ssh-uds--handle-local-socket handle)))
    (condition-case nil
        (envoy-uds--connect
         (envoy-ssh-uds--handle-local-socket handle)
         on-frame
         (lambda ()
           (envoy-ssh-uds--notify-disconnect handle))
         (lambda (uds-handle)
           (setf (envoy-ssh-uds--handle-uds-handle handle) uds-handle)
           (funcall on-ready handle)))
      (file-error nil)))
  (unless (or (envoy-ssh-uds--handle-disconnecting handle)
              (envoy-ssh-uds--handle-uds-handle handle))
    (cond
     ((and bootstrap-fn
           (not bootstrapped-p)
           (>= attempt envoy-ssh-bootstrap-attempt))
      (funcall bootstrap-fn)
      (run-with-timer envoy-ssh-connect-delay nil
                      #'envoy-ssh-uds--connect-retry
                      handle on-frame on-ready (1+ attempt) bootstrap-fn t))
     ((< attempt envoy-ssh-connect-attempts)
      (run-with-timer envoy-ssh-connect-delay nil
                      #'envoy-ssh-uds--connect-retry
                      handle on-frame on-ready (1+ attempt) bootstrap-fn bootstrapped-p))
     (t
      (error "Timed out waiting for SSH-forwarded Envoy socket at %s"
             (envoy-ssh-uds--handle-local-socket handle))))))

(defun envoy-ssh-uds--notify-disconnect (handle)
  "Notify HANDLE's disconnect callback exactly once."
  (unless (envoy-ssh-uds--handle-disconnecting handle)
    (setf (envoy-ssh-uds--handle-disconnecting handle) t)
    (when (envoy-ssh-uds--handle-on-disconnect handle)
      (funcall (envoy-ssh-uds--handle-on-disconnect handle)))))

(defun envoy-ssh-uds--sentinel (proc _event)
  "Handle SSH tunnel PROC state changes."
  (unless (process-live-p proc)
    (let ((handle (process-get proc 'envoy-ssh-uds-handle)))
      (when handle
        (envoy-ssh-uds--notify-disconnect handle)))))

(defun envoy-ssh-uds--send (handle stream-id payload)
  "Send STREAM-ID and PAYLOAD through SSH-backed HANDLE."
  (envoy-uds--send (envoy-ssh-uds--handle-uds-handle handle) stream-id payload))

(defun envoy-ssh-uds--disconnect (handle)
  "Disconnect SSH-backed HANDLE and release resources."
  (when handle
    (setf (envoy-ssh-uds--handle-disconnecting handle) t)
    (let ((uds-handle (envoy-ssh-uds--handle-uds-handle handle)))
      (when uds-handle
        (envoy-uds--disconnect uds-handle)))
    (let ((proc (envoy-ssh-uds--handle-ssh-process handle)))
      (when (and proc (process-live-p proc))
        (delete-process proc)))
    (let ((buf (envoy-ssh-uds--handle-ssh-buffer handle)))
      (when (and buf (buffer-live-p buf))
        (kill-buffer buf)))
    (let ((dir (envoy-ssh-uds--handle-socket-dir handle)))
      (when dir
        (ignore-errors (delete-directory dir t))))))

(defun envoy-ssh-uds--live-p (handle)
  "Non-nil if SSH-backed HANDLE still has a live tunnel and UDS session."
  (and handle
       (envoy-ssh-uds--handle-uds-handle handle)
       (envoy-uds--live-p (envoy-ssh-uds--handle-uds-handle handle))
       (let ((proc (envoy-ssh-uds--handle-ssh-process handle)))
         (and proc (process-live-p proc)))))

(provide 'envoy-transport)
;;; envoy-transport.el ends here
