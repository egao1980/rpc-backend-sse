(in-package #:rpc-backend-sse/tests)

(defun %echo (method params)
  (cond
    ((equal method "echo") params)
    ((equal method "sum") (+ (elt params 0) (elt params 1)))
    (t (error 'rpc-protocol:rpc-method-not-found))))

(defun %free-port ()
  (let* ((sock (usocket:socket-listen "127.0.0.1" 0 :reuseaddress t))
         (port (usocket:get-local-port sock)))
    (usocket:socket-close sock)
    port))

(defun %bind ()
  (http-server-backend-hunchentoot:use-hunchentoot-backend)
  ;; Synchronous SEND on http-backend-async runs a loop of its own per call.
  (setf http-backend-async:*event-backend-maker*
        (lambda () (event-backend-libuv:make-libuv-backend))
        http-protocol:*http-backend*
        (http-backend-async:make-async-backend))
  (sse-backend-http:use-http-sse-backend))

(deftest transport-class
  (ok (typep (rpc-backend-sse:make-sse-rpc-transport)
             'rpc-backend-sse:sse-rpc-transport)))

(defun %env (body &key (host "127.0.0.1:8080") origin (content-type "application/json")
                    (path "/rpc"))
  "A Clack env for POST PATH with BODY, as a browser or client would send it."
  (let ((headers (make-hash-table :test 'equal)))
    (when host (setf (gethash "host" headers) host))
    (when origin (setf (gethash "origin" headers) origin))
    (when content-type (setf (gethash "content-type" headers) content-type))
    (list* :request-method :post
           :path-info path
           :url-scheme "http"
           :server-port 8080
           :raw-body body
           :headers headers
           (and content-type (list :content-type content-type)))))

(defun %reply (app env)
  "(status message): APP's status and its one SSE event's data decoded (NIL when the
answer is not an event stream)."
  (let* ((res (sse-backend-clack:call-sse-app app env))
         (wire (third res))
         (events (and (stringp wire)
                      (search "text/event-stream" (or (getf (second res) :content-type) ""))
                      (with-input-from-string (in wire)
                        (sse-protocol:collect-sse-events in)))))
    (list (first res)
          (and events (rpc-protocol:decode-message (sse-protocol:sse-event-data (first events)))))))

(deftest make-rpc-sse-app-in-process
  (destructuring-bind (status msg)
      (%reply (rpc-backend-sse:make-rpc-sse-app #'%echo :path "/rpc")
              (%env (rpc-protocol:encode-request "echo" "hi" :id 1)))
    (ok (= 200 status))
    (ok (equal "hi" (gethash "result" msg)))))

(deftest live-sse-rpc
  (%bind)
  (let ((port (%free-port)))
    (http-server-protocol:with-server
        (s (rpc-backend-sse:make-rpc-sse-app #'%echo :path "/rpc")
           :host "127.0.0.1" :port port)
      (sleep 0.2)
      (let ((tx (rpc-backend-sse:make-sse-rpc-transport
                 :url (format nil "http://127.0.0.1:~a/rpc" port))))
        (ok (equal "hi" (rpc-protocol:rpc-call "echo" "hi" :transport tx :id 1)))
        (ok (= 3 (rpc-protocol:rpc-call "sum" #(1 2) :transport tx :id 2)))
        (ok (signals (rpc-protocol:rpc-call "nope" nil :transport tx :id 3)
                     'rpc-protocol:rpc-error))))))

(deftest body-limits-in-process
  ;; #8: bodies go through http-server-protocol's reader.
  (let ((app (rpc-backend-sse:make-rpc-sse-app #'%echo :path "/rpc")))
    (let ((http-server-protocol:*max-request-body-bytes* 8))
      (ok (eql 413 (first (funcall app (%env (rpc-protocol:encode-request "echo" "hi" :id 1)))))
          "over the limit: 413"))
    (ok (eql 400 (first (funcall app (%env (coerce #(123 255 125) '(vector (unsigned-byte 8)))))))
        "bad UTF-8: 400")
    (ok (eql 404 (first (sse-backend-clack:call-sse-app app (%env "{}" :path "/other"))))
        "other path: 404, body not read")))

;;; #14: a cross-site POST is refused before the handler runs.

(defvar *calls* 0)

(defun %counting (method params)
  (incf *calls*)
  (%echo method params))

(defparameter +request+
  "{\"jsonrpc\":\"2.0\",\"method\":\"echo\",\"params\":\"x\",\"id\":1}")

(deftest-parametrize cross-site-post-refused
    ((host origin content-type allowed-origins status)
     :ids ("text-plain" "no-content-type" "foreign-origin" "rebinding" "no-host"
           "null-origin" "same-origin" "no-origin" "listed-origin")
     ("127.0.0.1:8080" nil "text/plain" nil 415)
     ("127.0.0.1:8080" nil nil nil 415)
     ("127.0.0.1:8080" "https://evil.example" "application/json" nil 403)
     ("evil.example:8080" "http://evil.example:8080" "application/json" nil 403)
     (nil nil "application/json" nil 403)
     ("127.0.0.1:8080" "null" "application/json" nil 403)
     ("127.0.0.1:8080" "http://127.0.0.1:8080" "application/json" nil 200)
     ("localhost:8080" nil "application/json; charset=utf-8" nil 200)
     ("localhost:8080" "https://app.example" "application/json" '("https://app.example") 200))
  (let* ((*calls* 0)
         (app (rpc-backend-sse:make-rpc-sse-app #'%counting :path "/rpc"
                                                            :allowed-origins allowed-origins))
         (res (sse-backend-clack:call-sse-app
               app (%env +request+ :host host :origin origin :content-type content-type))))
    (ok (eql status (first res)) (format nil "~a / ~a / ~a -> ~a" host origin content-type
                                         (first res)))
    (ok (eql (if (eql status 200) 1 0) *calls*) "the handler runs only when allowed")))

;;; #15: bodies that are not a request object are answered, not signalled.

(defun %code (msg)
  (and (hash-table-p msg) (hash-table-p (gethash "error" msg))
       (gethash "code" (gethash "error" msg))))

(deftest-parametrize malformed-bodies
    ((body code)
     :ids ("truncated" "scalar" "empty-batch" "batch" "string" "method-number" "id-object")
     ("{\"jsonrpc\"" rpc-protocol:+parse-error+)
     ("42" rpc-protocol:+invalid-request+)
     ("[]" rpc-protocol:+invalid-request+)
     ("[{\"jsonrpc\":\"2.0\",\"method\":\"echo\",\"id\":1},{\"jsonrpc\":\"2.0\",\"method\":\"echo\",\"id\":2}]"
      rpc-protocol:+invalid-request+)
     ("\"echo\"" rpc-protocol:+invalid-request+)
     ("{\"jsonrpc\":\"2.0\",\"method\":42,\"id\":1}" rpc-protocol:+invalid-request+)
     ("{\"jsonrpc\":\"2.0\",\"method\":\"echo\",\"id\":{}}" rpc-protocol:+invalid-request+))
  (let ((reply (handler-case (%reply (rpc-backend-sse:make-rpc-sse-app #'%echo :path "/rpc")
                                     (%env body))
                 (error (c) (list :escaped (princ-to-string c))))))
    (ok (and (integerp (first reply)) (< (first reply) 500))
        (format nil "~a: answered below 500, got ~s" body (first reply)))
    (ok (eql code (%code (second reply))))))

(deftest internal-errors-hide-their-text
  (flet ((leaky (method params)
           (declare (ignore method params))
           (error "secret /etc/passwd detail")))
    (let ((msg (second (%reply (rpc-backend-sse:make-rpc-sse-app #'leaky :path "/rpc")
                               (%env (rpc-protocol:encode-request "x" nil :id 3))))))
      (ok (eql rpc-protocol:+internal-error+ (%code msg)))
      (ok (equal "internal error" (gethash "message" (gethash "error" msg)))))))

;;; rpc-backend-http#13 finding 12: the client.

(defun %fixed-sse-app (data)
  (sse-backend-clack:make-sse-app
   (lambda (env)
     (declare (ignore env))
     (list (if data
               (sse-protocol:make-sse-event :event "message" :data data)
               (sse-protocol:make-sse-event :event "message" :data ""))))))

(deftest client-bad-response-shapes-are-rpc-errors
  (%bind)
  (dolist (data '("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":\"boom\"}"
                  "[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":1}]"
                  "42" nil))
    (let ((port (%free-port)))
      (http-server-protocol:with-server (s (%fixed-sse-app data) :host "127.0.0.1" :port port)
        (sleep 0.2)
        (let ((tx (rpc-backend-sse:make-sse-rpc-transport
                   :url (format nil "http://127.0.0.1:~a/rpc" port))))
          (ok (eq :rpc-error
                  (handler-case (progn (rpc-protocol:rpc-call "x" nil :transport tx :id 1) :none)
                    (rpc-protocol:rpc-error () :rpc-error)
                    (error (c) (type-of c))))
              (format nil "rpc-call on ~s" data)))))))

(deftest live-serve-refuses-foreign-origin
  (%bind)
  (let* ((port (%free-port))
         (url (format nil "http://127.0.0.1:~a/rpc" port))
         (server (rpc-protocol:backend-rpc-serve (rpc-backend-sse:make-sse-rpc-transport)
                                                 #'%echo :port port :path "/rpc")))
    (unwind-protect
         (progn
           (sleep 0.2)
           (let ((res (http:post url :content +request+
                                     :headers '(("content-type" . "application/json")
                                                ("origin" . "https://evil.example")))))
             (ok (eql 403 (http-protocol:response-status res)) "rpc-serve: foreign Origin, 403"))
           (let ((res (http:post url :content +request+
                                     :headers '(("content-type" . "text/plain")))))
             (ok (eql 415 (http-protocol:response-status res)) "rpc-serve: text/plain, 415"))
           (ok (equal "x" (rpc-protocol:rpc-call "echo" "x"
                                                 :transport (rpc-backend-sse:make-sse-rpc-transport
                                                             :url url)
                                                 :id 1))
               "the client still gets through"))
      (http-server-protocol:stop server))))

;;; rpc-backend-sse#17 (rpc-protocol#10): :authenticate binds rpc-protocol:*rpc-principal*.

(defun %header-principal (env)
  "Test authenticator: the X-Test-Principal header, NIL without one."
  (gethash "x-test-principal" (getf env :headers)))

(defun %whoami (method params)
  (declare (ignore method params))
  (or rpc-protocol:*rpc-principal* "anonymous"))

(defun %env-as (principal body)
  (let ((env (%env body)))
    (when principal
      (setf (gethash "x-test-principal" (getf env :headers)) principal))
    env))

(deftest authenticate-binds-principal-in-process
  (let ((app (rpc-backend-sse:make-rpc-sse-app #'%whoami :path "/rpc"
                                                         :authenticate #'%header-principal))
        (request (rpc-protocol:encode-request "whoami" nil :id 1)))
    (ok (equal "alice" (gethash "result" (second (%reply app (%env-as "alice" request))))))
    (ok (equal "anonymous" (gethash "result" (second (%reply app (%env-as nil request)))))))
  (testing "without :authenticate every caller is anonymous, header or not"
    (let ((app (rpc-backend-sse:make-rpc-sse-app #'%whoami :path "/rpc"))
          (rpc-protocol:*rpc-principal* "server-thread-value"))
      (ok (equal "anonymous"
                 (gethash "result" (second (%reply app (%env-as "alice"
                                                                (rpc-protocol:encode-request
                                                                 "whoami" nil :id 1))))))))))

(defvar *arrived* nil)
(defvar *release* nil)

(defun %principal-across-a-meeting (method params)
  "All callers' handlers are in flight together: each reads the principal, waits
for the test to let them go on (at most 5 s), and reads it again."
  (declare (ignore method params))
  (let ((before rpc-protocol:*rpc-principal*))
    (stack-concurrency:signal-semaphore *arrived*)
    (stack-concurrency:wait-on-semaphore *release* :timeout 5)
    (list (or before "anonymous") (or rpc-protocol:*rpc-principal* "anonymous"))))

(defun %call-as (url principal)
  "One JSON-RPC call over SSE with an X-Test-Principal header (the transport sends
no extra headers). → the result."
  (let ((conn (sse-protocol:open-sse
               url :method :post
               :content (rpc-protocol:encode-request "whoami" nil :id 1)
               :headers (list* '("content-type" . "application/json")
                               (and principal
                                    (list (cons "x-test-principal" principal)))))))
    (unwind-protect
         (rpc-protocol-json:response-result
          (sse-protocol:sse-event-data (sse-protocol:read-sse-event conn)))
      (sse-protocol:close-sse conn))))

(deftest live-concurrent-callers-see-their-own-principal
  (%bind)
  ;; Global values: the handlers run in the server's threads.
  (setf *arrived* (stack-concurrency:make-semaphore)
        *release* (stack-concurrency:make-semaphore))
  (let* ((port (%free-port))
         (url (format nil "http://127.0.0.1:~a/rpc" port))
         ;; Through rpc-serve: its options reach this backend (rpc-protocol 0.3.0).
         (server (rpc-protocol:rpc-serve #'%principal-across-a-meeting
                                         :transport (rpc-backend-sse:make-sse-rpc-transport)
                                         :port port :path "/rpc"
                                         :authenticate #'%header-principal)))
    (unwind-protect
         (progn
           (sleep 0.2)
           (let ((callers (loop for who in '("alice" "bob" nil)
                                collect (let ((who who))
                                          (stack-concurrency:make-thread
                                           (lambda () (%call-as url who))
                                           :name "rpc-principal caller")))))
             (ok (loop repeat 3
                       always (stack-concurrency:wait-on-semaphore *arrived* :timeout 5))
                 "three handlers in flight at once")
             (stack-concurrency:signal-semaphore *release* :count 3)
             (let ((answers (mapcar (lambda (th)
                                      (coerce (stack-concurrency:join-thread th :timeout 10)
                                              'list))
                                    callers)))
               (ok (equal '("alice" "alice") (first answers)))
               (ok (equal '("bob" "bob") (second answers)))
               (ok (equal '("anonymous" "anonymous") (third answers))))))
      (stack-concurrency:signal-semaphore *release* :count 3)
      (http-server-protocol:stop server))))
