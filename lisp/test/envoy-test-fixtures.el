;;; envoy-test-fixtures.el --- Live UDS session helpers for Envoy ERT -*- lexical-binding: t; -*-

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'envoy)
(require 'envoy-transport)
(require 'futur)

(defvar envoy-test--fixtures-directory
  (file-name-directory
   (or load-file-name
       (and (boundp 'byte-compile-current-file) byte-compile-current-file)
       (error "envoy-test-fixtures: cannot resolve own path")))
  "Directory containing this file (set at load / compile time).")

(defun envoy-test--repo-root ()
  "Repository root (parent of `lisp/')."
  (expand-file-name "../.." envoy-test--fixtures-directory))

(defun envoy-test--zig-bin-dir ()
  (expand-file-name "zig-out/bin" (envoy-test--repo-root)))

(defun envoy-test--socket-root ()
  "Return the repo-local directory used for live test sockets."
  (let ((dir (expand-file-name ".tmp/test-sockets" (envoy-test--repo-root))))
    (make-directory dir t)
    dir))

(defun envoy-test--make-socket-dir (prefix)
  "Create and return a repo-local temporary socket directory for PREFIX."
  (make-temp-file (expand-file-name prefix (envoy-test--socket-root)) t))

(defun envoy-test--expected-envoy-binary ()
  "Absolute path to the native `envoy-<target>' in `envoy-test--zig-bin-dir'."
  (expand-file-name
   (concat "envoy-" (envoy-uds--local-daemon-target))
   (file-name-as-directory (envoy-test--zig-bin-dir))))

(defun envoy-test--maybe-skip-unless-binary ()
  (unless (file-executable-p (envoy-test--expected-envoy-binary))
    (ert-skip
     (format "missing executable %s — run `zig build' at the repo root"
             (envoy-test--expected-envoy-binary)))))

(defun envoy-test--kill-stray-envoy-processes ()
  "Stop leftover network or daemon subprocesses from tests."
  (dolist (p (process-list))
    (let ((n (process-name p)))
      (when (or (equal n "envoy-transport") (equal n "envoy-daemon"))
        (ignore-errors (delete-process p))))))

(defun envoy-test--teardown-connection (conn)
  "Shut down daemon (if possible) and disconnect CONN."
  (ignore-errors
    (when (and conn (eq (envoy-connection-state conn) 'ready))
      (futur-blocking-wait-to-get-result (envoy-request conn "shutdown"))))
  (ignore-errors
    (when (and conn (envoy-connection-live-p conn))
      (envoy-disconnect conn))))

(defun envoy-test--session-cleanup (conn sock-dir)
  (envoy-test--teardown-connection conn)
  (envoy-test--kill-stray-envoy-processes)
  (ignore-errors (delete-directory sock-dir t)))

(cl-defmacro envoy-test--with-conn (bindings &body body)
  "Run BODY with CONN bound to a live handshake-complete connection.
BINDINGS is (CONN) or (CONN :on-event FORM)."
  (declare (indent 1))
  (unless (and (listp bindings) (symbolp (car bindings)))
    (error "envoy-test--with-conn: expected (CONN ...)"))
  (let* ((conn-sym (car bindings))
         (tail (cdr bindings))
         (on-event
          (pcase tail
            (`nil nil)
            (`(:on-event ,form) form)
            (_ (error "envoy-test--with-conn: use (CONN) or (CONN :on-event FORM)")))))
    `(progn
       (envoy-test--maybe-skip-unless-binary)
       (let* ((envoy-binaries-directory (envoy-test--zig-bin-dir))
              (sock-dir (envoy-test--make-socket-dir "envoy-ert-"))
              (socket-path (expand-file-name "daemon.sock" sock-dir))
              (,conn-sym nil))
         (unwind-protect
             (progn
               (setq ,conn-sym
                     (futur-blocking-wait-to-get-result
                      (envoy-start :backend (envoy-uds-backend socket-path)
                                   :on-event ,on-event)))
               ,@body)
           (envoy-test--session-cleanup ,conn-sym sock-dir))))))

(provide 'envoy-test-fixtures)
;;; envoy-test-fixtures.el ends here
