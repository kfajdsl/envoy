;;; envoy-test.el --- Tests for envoy.el -*- lexical-binding: t; -*-

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'envoy)
(require 'envoy-transport)
(require 'futur)
(require 'envoy-test-fixtures)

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

;;;; envoy-request over live UDS

(ert-deftest envoy-request-returns-futur ()
  "envoy-request stores a futur in pending before the response arrives."
  (envoy-test--with-conn (conn)
    (let ((f (envoy-request conn "ping")))
      (should (futur-p f))
      (should (= (hash-table-count (envoy-connection-pending conn)) 1))
      (should (equal (futur-blocking-wait-to-get-result f) t)))))

(ert-deftest envoy-request-resolves-on-response ()
  "A ping receives a real pong from the daemon."
  (envoy-test--with-conn (conn)
    (let ((f (envoy-request conn "ping")))
      (should (equal (futur-blocking-wait-to-get-result f) t))
      (should (= (hash-table-count (envoy-connection-pending conn)) 0)))))

(ert-deftest envoy-request-error-fails-futur ()
  "load_chunk with invalid Lua fails the futur."
  (envoy-test--with-conn (conn)
    (let ((f (envoy-request conn "load_chunk" "x" "bad lua")))
      (should-error (futur-blocking-wait-to-get-result f)))))

(ert-deftest envoy-load-chunk-evaluates-source-and-preserves-loader ()
  "load_chunk evaluates source and cannot shadow itself."
  (envoy-test--with-conn (conn)
    (should-error
     (futur-blocking-wait-to-get-result
      (envoy-request
       conn "load_chunk" "shadow-load-chunk"
       "envoy.handlers.load_chunk = function(msg) envoy.send(0, {'ok', msg[2], 'overridden'}) end")))
    (should (equal (futur-blocking-wait-to-get-result
                    (envoy-request conn "load_chunk" "mark-load-chunk"
                                   (concat
                                    "envoy._load_chunk_seen = 1\n"
                                    "envoy.handlers.load_chunk_test = function(msg) end")))
                   "chunk loaded"))
    (should (equal (futur-blocking-wait-to-get-result
                    (envoy-request conn "load_chunk" "check-load-chunk"
                                   (concat
                                    "assert(envoy._load_chunk_seen == 1)\n"
                                    "assert(type(envoy.handlers.load_chunk_test) == 'function')")))
                   "chunk loaded"))))

(ert-deftest envoy-request-multiple-independent ()
  "Concurrent requests resolve with correct results."
  (envoy-test--with-conn (conn)
    (let ((f1 (envoy-request conn "ping"))
          (f2 (envoy-request conn "list_processes")))
      (should (equal (futur-blocking-wait-to-get-result f1) t))
      (let ((procs (futur-blocking-wait-to-get-result f2)))
        (should (sequencep procs))))))

;;;; Handshake and control path

(ert-deftest envoy-handshake-and-server-info ()
  "Transport comes up, hello completes, and hello_ok metadata is present."
  (envoy-test--with-conn (conn)
    (should (eq (envoy-connection-state conn) 'ready))
    (should (envoy-connection-live-p conn))
    (should (equal (plist-get (envoy-connection-server-info conn) :name)
                   "envoy"))))

(ert-deftest envoy-dispatch-process-created ()
  (envoy-test--with-conn (conn)
    (let* ((f (envoy-request conn "create_process" "/tmp" '("sh" "-c" "true") nil))
           (pid (futur-blocking-wait-to-get-result f)))
      (should (integerp pid))
      (should (> pid 0)))))

(ert-deftest envoy-dispatch-stream-opened ()
  (envoy-test--with-conn (conn)
    (let* ((pid (futur-blocking-wait-to-get-result
                 (envoy-request conn "create_process" "/tmp" '("sleep" "2") nil)))
           (f (envoy-request conn "open_stream" 5 pid 0)))
      (should (equal (futur-blocking-wait-to-get-result f)
                     `(5 ,pid))))))

(ert-deftest envoy-dispatch-process-exited ()
  "Daemon pushes process-exited when the child exits."
  (let (events)
    (envoy-test--with-conn (conn :on-event (lambda (&rest args) (push args events)))
      (let ((pid (futur-blocking-wait-to-get-result
                  (envoy-request conn "create_process" "/tmp" '("sh" "-c" "exit 0") nil))))
        (should (integerp pid))
        (cl-loop repeat 200
                 until (cl-find-if (lambda (e) (eq (car e) 'process-exited)) events)
                 do (sleep-for 0 20))
        (let ((ex (cl-find-if (lambda (e) (eq (car e) 'process-exited)) events)))
          (should ex)
          (should (equal (cadr ex) pid)))))))

(ert-deftest envoy-dispatch-stream-closed ()
  "When a bound stream's process exits, stream-closed is emitted."
  (let (events)
    (envoy-test--with-conn (conn :on-event (lambda (&rest args) (push args events)))
      (let* ((pid (futur-blocking-wait-to-get-result
                   (envoy-request conn "create_process" "/tmp" '("sleep" "3") nil)))
             (_ (futur-blocking-wait-to-get-result
                 (envoy-request conn "open_stream" 11 pid 0))))
        (envoy-set-stream-handler conn 11 #'ignore)
        (should (equal (futur-blocking-wait-to-get-result
                        (envoy-ack-stream conn 11))
                       "stream acked"))
        (cl-loop repeat 400
                 until (cl-find-if (lambda (e) (eq (car e) 'stream-closed)) events)
                 do (sleep-for 0 20))
        (let ((sc (cl-find-if (lambda (e) (eq (car e) 'stream-closed)) events)))
          (should sc)
          (should (equal (cadr sc) 11)))
        (should-not (gethash 11 (envoy-connection-stream-handlers conn)))))))

(ert-deftest envoy-stream-eof-on-process-exit ()
  "Bound process streams deliver an empty payload as EOF after ACK."
  (let (chunks)
    (envoy-test--with-conn (conn)
      (let* ((pid (futur-blocking-wait-to-get-result
                   (envoy-request conn "create_process" "/tmp" '("sh" "-c" "printf done") nil)))
             (_ (futur-blocking-wait-to-get-result
                 (envoy-request conn "open_stream" 17 pid 1024))))
        (envoy-set-stream-handler
         conn 17
         (lambda (_sid payload)
           (push payload chunks)))
        (futur-blocking-wait-to-get-result (envoy-ack-stream conn 17))
        (cl-loop repeat 200
                 until (member "" chunks)
                 do (sleep-for 0 20))
        (setq chunks (nreverse chunks))
        (should (equal chunks '("done" "")))))))

;;;; Cleanup

(ert-deftest envoy-cleanup-fails-pending-futurs ()
  "Cleanup fails all pending request futurs."
  (envoy-test--with-conn (conn)
    (let ((f (envoy-request conn "ping")))
      (envoy--cleanup conn)
      (should-error (futur-blocking-wait-to-get-result f))
      (should (eq (envoy-connection-state conn) 'disconnected))
      (should-not (envoy-connection-handle conn)))))

;;;; Stream id allocator

(ert-deftest envoy-stream-id-allocator ()
  (let ((c (envoy-connection--create)))
    (should (= (envoy-alloc-stream-id c) 1))
    (should (= (envoy-alloc-stream-id c) 2))))

;;;; Multiple connections

(ert-deftest envoy-multiple-connections ()
  "Two UDS backends on different sockets are independent."
  (envoy-test--maybe-skip-unless-binary)
  (let* ((envoy-binaries-directory (envoy-test--zig-bin-dir))
         (dir-a (envoy-test--make-socket-dir "envoy-erta-"))
         (dir-b (envoy-test--make-socket-dir "envoy-ertb-"))
         (sock-a (expand-file-name "daemon.sock" dir-a))
         (sock-b (expand-file-name "daemon.sock" dir-b))
         ca cb)
    (unwind-protect
        (progn
          (setq ca (futur-blocking-wait-to-get-result
                    (envoy-start :backend (envoy-uds-backend sock-a))))
          (setq cb (futur-blocking-wait-to-get-result
                    (envoy-start :backend (envoy-uds-backend sock-b))))
          (should-not (eq ca cb))
          (let ((f (envoy-request ca "ping")))
            (should (= (hash-table-count (envoy-connection-pending ca)) 1))
            (should (= (hash-table-count (envoy-connection-pending cb)) 0))
            (should (equal (futur-blocking-wait-to-get-result f) t))))
      (envoy-test--teardown-connection ca)
      (envoy-test--teardown-connection cb)
      (envoy-test--kill-stray-envoy-processes)
      (ignore-errors (delete-directory dir-a t))
      (ignore-errors (delete-directory dir-b t)))))

(provide 'envoy-test)
;;; envoy-test.el ends here
