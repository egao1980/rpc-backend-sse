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

(deftest make-rpc-sse-app-in-process
  (let* ((app (rpc-backend-sse:make-rpc-sse-app #'%echo :path "/rpc"))
         (body (rpc-protocol:encode-request "echo" "hi" :id 1))
         (env (list :request-method :post
                    :path-info "/rpc"
                    :raw-body body
                    :headers (make-hash-table :test 'equal)))
         ;; sse-backend-clack >= 0.1.1 returns a Clack streaming function;
         ;; call-sse-app drives it and yields (status headers wire-string).
         (res (sse-backend-clack:call-sse-app app env))
         (wire (third res))
         (evs (with-input-from-string (in wire)
                (sse-protocol:collect-sse-events in)))
         (msg (rpc-protocol:decode-message
               (sse-protocol:sse-event-data (first evs)))))
    (ok (= 200 (first res)))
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
      (ok (eql 413 (first (funcall app (list :request-method :post :path-info "/rpc"
                                             :raw-body (rpc-protocol:encode-request
                                                        "echo" "hi" :id 1)))))
          "over the limit: 413"))
    (ok (eql 400 (first (funcall app (list :request-method :post :path-info "/rpc"
                                           :raw-body (coerce #(123 255 125)
                                                             '(vector (unsigned-byte 8)))))))
        "bad UTF-8: 400")
    (ok (eql 404 (first (sse-backend-clack:call-sse-app
                         app (list :request-method :post :path-info "/other"
                                   :raw-body "{}"))))
        "other path: 404, body not read")))
