;;; envoy-transport-test.el --- Tests for envoy-transport -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'seq)
(require 'envoy-transport)
(require 'envoy-test-fixtures)

;;; Byte helpers

(ert-deftest envoy-transport-u32be-roundtrip ()
  (dolist (n '(0 1 255 256 65535 65536 #xdeadbeef))
    (let ((bytes (envoy-transport--encode-u32be n)))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert bytes)
        (should (= (envoy-transport--u32be-at (point-min)) n))))))

(ert-deftest envoy-transport-i32be-roundtrip ()
  (dolist (n '(0 1 127 -1 -128 #x7fffffff (- #x80000000)))
    (let ((bytes (envoy-transport--encode-i32be (eval n))))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert bytes)
        (should (= (envoy-transport--i32be-at (point-min)) (eval n)))))))

;;; Frame encoding

(ert-deftest envoy-transport-encode-frame-structure ()
  "Verify wire layout: u32be(frame_len) + i32be(stream_id) + payload."
  (let* ((payload (unibyte-string 1 2 3 4))
         (frame (envoy-transport-encode-frame 42 payload)))
    (should (= (length frame) (+ 4 4 4)))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert frame)
      (should (= (envoy-transport--u32be-at 1) 8))
      (should (= (envoy-transport--i32be-at 5) 42))
      (should (equal (buffer-substring-no-properties 9 13) payload)))))

(ert-deftest envoy-transport-encode-empty-payload ()
  "An empty payload still produces a valid frame with frame_len=4."
  (let ((frame (envoy-transport-encode-frame 0 "")))
    (should (= (length frame) 8))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert frame)
      (should (= (envoy-transport--u32be-at 1) 4))
      (should (= (envoy-transport--i32be-at 5) 0)))))

;;; Frame parser (drain-frames)

(defun envoy-test--make-recv-buffer ()
  "Create a fresh unibyte recv buffer for testing."
  (let ((buf (generate-new-buffer " *test-recv*")))
    (with-current-buffer buf (set-buffer-multibyte nil))
    buf))

(ert-deftest envoy-transport-drain-single-frame ()
  "Parser extracts a single complete frame."
  (let* ((dispatched nil)
         (buf (envoy-test--make-recv-buffer)))
    (with-current-buffer buf
      (insert (envoy-transport-encode-frame 7 "hello")))
    (envoy-transport-drain-frames
     buf (lambda (sid pl) (push (cons sid pl) dispatched)))
    (should (= (length dispatched) 1))
    (should (= (caar dispatched) 7))
    (should (equal (cdar dispatched) "hello"))
    (should (= (buffer-size buf) 0))
    (kill-buffer buf)))

(ert-deftest envoy-transport-drain-multiple-frames ()
  "Parser extracts multiple queued frames in order."
  (let* ((dispatched nil)
         (buf (envoy-test--make-recv-buffer)))
    (with-current-buffer buf
      (insert (envoy-transport-encode-frame 1 "aaa"))
      (insert (envoy-transport-encode-frame 2 "bbb"))
      (insert (envoy-transport-encode-frame 3 "ccc")))
    (envoy-transport-drain-frames
     buf (lambda (sid pl) (push (cons sid pl) dispatched)))
    (setq dispatched (nreverse dispatched))
    (should (= (length dispatched) 3))
    (should (= (caar dispatched) 1))
    (should (equal (cdar dispatched) "aaa"))
    (should (= (car (nth 2 dispatched)) 3))
    (kill-buffer buf)))

(ert-deftest envoy-transport-drain-partial-frame ()
  "Parser leaves partial data in the buffer untouched."
  (let* ((dispatched nil)
         (buf (envoy-test--make-recv-buffer))
         (on-frame (lambda (sid pl) (push (cons sid pl) dispatched))))
    (with-current-buffer buf
      (insert (envoy-transport-encode-frame 1 "full"))
      (insert (substring (envoy-transport-encode-frame 2 "partial") 0 6)))
    (envoy-transport-drain-frames buf on-frame)
    (should (= (length dispatched) 1))
    (should (= (caar dispatched) 1))
    (should (= (buffer-size buf) 6))
    ;; Feed the rest
    (with-current-buffer buf
      (goto-char (point-max))
      (insert (substring (envoy-transport-encode-frame 2 "partial") 6)))
    (envoy-transport-drain-frames buf on-frame)
    (should (= (length dispatched) 2))
    (should (= (caar dispatched) 2))
    (should (equal (cdar dispatched) "partial"))
    (kill-buffer buf)))

(ert-deftest envoy-transport-drain-negative-stream-id ()
  "Parser correctly handles negative stream ids."
  (let* ((dispatched nil)
         (buf (envoy-test--make-recv-buffer)))
    (with-current-buffer buf
      (insert (envoy-transport-encode-frame -1 "neg")))
    (envoy-transport-drain-frames
     buf (lambda (sid pl) (push (cons sid pl) dispatched)))
    (should (= (caar dispatched) -1))
    (kill-buffer buf)))

;;; UDS live session

(ert-deftest envoy-uds-live-handshake ()
  "Real UDS backend starts the daemon and completes the client handshake."
  (envoy-test--with-conn (conn)
    (should (equal (envoy-backend-name (envoy-connection-backend conn)) "uds"))
    (should (envoy-connection-live-p conn))))

(ert-deftest envoy-ssh-command-builders ()
  (let ((tunnel (envoy-ssh--tunnel-command
                 "ssh" "example.com" "alice" 2222 '("-v")
                 "/tmp/local.sock" "/tmp/remote.sock"))
        (bootstrap (envoy-ssh--remote-start-command
                    "ssh" "example.com" "alice" 2222 '("-v")
                    "/usr/bin/envoy" "/tmp/remote.sock")))
    (should (equal tunnel
                   '("ssh" "-p" "2222" "-v" "alice@example.com"
                     "-N" "-o" "ExitOnForwardFailure=yes"
                     "-o" "StreamLocalBindUnlink=yes"
                     "-L" "/tmp/local.sock:/tmp/remote.sock")))
    (should (equal (seq-take bootstrap 5)
                   '("ssh" "-p" "2222" "-v" "alice@example.com")))
    (should (string-match-p "/usr/bin/envoy" (mapconcat #'identity bootstrap " ")))))

(provide 'envoy-transport-test)
;;; envoy-transport-test.el ends here
