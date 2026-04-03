;;; envoy-test.el --- Tests for envoy.el -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'envoy)
(require 'futur)

;;;; Helpers

(defun envoy-test--mock-backend (&optional send-fn)
  "Create a mock backend.  Connect calls on-ready synchronously.
SEND-FN, if provided, is called with (handle stream-id payload)."
  (envoy-backend--create
   :name "mock"
   :start #'ignore
   :connect (lambda (_on-frame _on-disconnect on-ready)
              (funcall on-ready 'mock-handle))
   :send (or send-fn (lambda (_h _s _p)))
   :disconnect #'ignore
   :live-p (lambda (_h) t)))

(defun envoy-test--connected-conn (&optional send-fn on-event)
  "Return a connection in `connected' state with a mock backend.
SEND-FN captures outbound payloads.  ON-EVENT receives push events."
  (let* ((backend (envoy-test--mock-backend send-fn))
         (conn (envoy-connection--create
                :backend backend
                :handle 'mock-handle
                :on-event on-event
                :state 'connected)))
    conn))

;;;; Msgpack roundtrips (protocol sanity)

(ert-deftest envoy-msgpack-hello-roundtrip ()
  (let* ((msg '("hello" "emacs-envoy"))
         (decoded (msgpack-read-from-string (msgpack-encode msg))))
    (should (equal decoded msg))))

(ert-deftest envoy-msgpack-create-process-roundtrip ()
  (let* ((msg '("create_process" 1 "/tmp" ("bash" "-l") t))
         (decoded (msgpack-read-from-string (msgpack-encode msg))))
    (should (equal decoded msg))))

;;;; Request id allocation

(ert-deftest envoy-next-id-monotonic ()
  (let ((c (envoy-connection--create)))
    (should (= (envoy--next-id c) 1))
    (should (= (envoy--next-id c) 2))
    (should (= (envoy--next-id c) 3))))

;;;; envoy-request returns a futur

(ert-deftest envoy-request-returns-futur ()
  "envoy-request stores a futur in pending and sends the message."
  (let* ((sent nil)
         (conn (envoy-test--connected-conn
                (lambda (_h _s p) (setq sent p)))))
    (let ((f (envoy-request conn "ping")))
      (should (futur-p f))
      (should sent)
      (should (= (hash-table-count (envoy-connection-pending conn)) 1)))))

(ert-deftest envoy-request-resolves-on-response ()
  "Simulating a pong response delivers the futur."
  (let* ((conn (envoy-test--connected-conn)))
    (let ((f (envoy-request conn "ping")))
      (envoy--handle-control conn '("pong" 1))
      (should (equal (futur-blocking-wait-to-get-result f) t))
      (should (= (hash-table-count (envoy-connection-pending conn)) 0)))))

(ert-deftest envoy-request-error-fails-futur ()
  "An error response fails the futur."
  (let* ((conn (envoy-test--connected-conn))
         (f (envoy-request conn "load_chunk" "x" "bad lua")))
    (envoy--handle-control conn '("error" 1 "syntax error"))
    (should-error (futur-blocking-wait-to-get-result f))))

(ert-deftest envoy-request-multiple-independent ()
  "Multiple requests resolve independently."
  (let* ((conn (envoy-test--connected-conn))
         (f1 (envoy-request conn "ping"))
         (f2 (envoy-request conn "list_processes")))
    (envoy--handle-control conn '("processes" 2 ((id . 1))))
    (envoy--handle-control conn '("pong" 1))
    (should (equal (futur-blocking-wait-to-get-result f1) t))
    (should (equal (futur-blocking-wait-to-get-result f2) '((id . 1))))))

;;;; Control dispatch

(ert-deftest envoy-dispatch-hello-ok ()
  "hello_ok sets state to ready and delivers the ready futur."
  (let* ((backend (envoy-test--mock-backend))
         (conn (envoy-connection--create :backend backend :handle 'h
                                         :state 'connected))
         (f (futur-new (lambda (fut)
                         (setf (envoy-connection-ready-futur conn) fut)
                         nil))))
    (envoy--handle-control conn '("hello_ok" "envoy" 1))
    (should (eq (envoy-connection-state conn) 'ready))
    (should (eq (futur-blocking-wait-to-get-result f) conn))
    (should (equal (plist-get (envoy-connection-server-info conn) :name)
                   "envoy"))))

(ert-deftest envoy-dispatch-process-created ()
  (let* ((conn (envoy-test--connected-conn))
         (f (envoy-request conn "create_process" "/tmp" '("sh") t)))
    (envoy--handle-control conn '("process_created" 1 42))
    (should (= (futur-blocking-wait-to-get-result f) 42))))

(ert-deftest envoy-dispatch-stream-opened ()
  (let* ((conn (envoy-test--connected-conn))
         (f (envoy-request conn "open_stream" 5 "stdout" 42 0)))
    (envoy--handle-control conn '("stream_opened" 1 5 "stdout" 42))
    (should (equal (futur-blocking-wait-to-get-result f)
                   '(5 "stdout" 42)))))

(ert-deftest envoy-dispatch-process-exited ()
  "process_exited emits through on-event."
  (let* ((events nil)
         (conn (envoy-test--connected-conn
                nil (lambda (&rest args) (push args events)))))
    (envoy--handle-control conn '("process_exited" 42 0))
    (should (= (length events) 1))
    (should (eq (caar events) 'process-exited))))

(ert-deftest envoy-dispatch-stream-closed ()
  "stream_closed removes the handler and emits."
  (let* ((events nil)
         (conn (envoy-test--connected-conn
                nil (lambda (&rest args) (push args events)))))
    (puthash 5 #'ignore (envoy-connection-stream-handlers conn))
    (envoy--handle-control conn '("stream_closed" 5 "detached"))
    (should-not (gethash 5 (envoy-connection-stream-handlers conn)))
    (should (eq (caar events) 'stream-closed))))

;;;; Cleanup

(ert-deftest envoy-cleanup-fails-pending-futurs ()
  "Cleanup fails all pending request futurs."
  (let* ((conn (envoy-test--connected-conn))
         (f (envoy-request conn "ping")))
    (envoy--cleanup conn)
    (should-error (futur-blocking-wait-to-get-result f))
    (should (eq (envoy-connection-state conn) 'disconnected))
    (should-not (envoy-connection-handle conn))))

;;;; Stream id allocator

(ert-deftest envoy-stream-id-allocator ()
  (let ((c (envoy-connection--create)))
    (should (= (envoy-alloc-stream-id c) 1))
    (should (= (envoy-alloc-stream-id c) 2))))

;;;; begin-connection wiring

(ert-deftest envoy-begin-connection-wires-transport ()
  "begin-connection connects backend and starts handshake."
  (let* ((sent nil)
         (backend (envoy-backend--create
                   :name "mock" :start #'ignore
                   :connect (lambda (_of _od on-ready)
                              (funcall on-ready 'h))
                   :send (lambda (_h _s p) (setq sent p))
                   :disconnect #'ignore
                   :live-p (lambda (_) t)))
         (f (futur-new (lambda (fut)
                         (envoy--begin-connection
                          backend (envoy-backend-connect backend) nil fut)
                         nil))))
    (should sent)
    (should (not (null f)))))

;;;; Multiple connections

(ert-deftest envoy-multiple-connections ()
  "Two connections with different backends are independent."
  (let* ((a-sent nil) (b-sent nil)
         (mk (lambda (name sink)
                (envoy-backend--create
                 :name name :start #'ignore
                 :connect (lambda (_of _od or) (funcall or 'h))
                 :send (lambda (_h _s p) (funcall sink p))
                 :disconnect #'ignore :live-p (lambda (_) t))))
         (ba (funcall mk "a" (lambda (p) (setq a-sent p))))
         (bb (funcall mk "b" (lambda (p) (setq b-sent p))))
         (ca (envoy--begin-connection ba (envoy-backend-connect ba) nil nil))
         (cb (envoy--begin-connection bb (envoy-backend-connect bb) nil nil)))
    (should-not (eq ca cb))
    (setq a-sent nil b-sent nil)
    (envoy-request ca "ping")
    (should a-sent)
    (should-not b-sent)))

(provide 'envoy-test)
;;; envoy-test.el ends here
