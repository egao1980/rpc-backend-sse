(in-package #:rpc-backend-sse)

(defclass sse-rpc-transport (rpc-protocol:rpc-transport)
  ((url :initarg :url :initform nil :accessor transport-url)
   (next-id :initform 0 :accessor transport-next-id)))

(defun make-sse-rpc-transport (&key url)
  (make-instance 'sse-rpc-transport :url url))

(defun use-sse-rpc-transport (&key url)
  (setf rpc-protocol:*rpc-transport* (make-sse-rpc-transport :url url)))

(defun %raise-rpc (msg)
  (let ((err (gethash "error" msg)))
    (if err
        (error 'rpc-protocol:rpc-error
               :code (or (gethash "code" err) rpc-protocol:+internal-error+)
               :message (gethash "message" err)
               :data (gethash "data" err))
        (gethash "result" msg))))

(defun %dispatch-wire (handler body)
  (let* ((msg (if (plusp (length body))
                  (rpc-protocol:decode-message body)
                  (error 'rpc-protocol:rpc-error
                         :message "empty JSON-RPC body"
                         :code rpc-protocol:+invalid-request+)))
         (method (gethash "method" msg))
         (params (gethash "params" msg))
         (id (gethash "id" msg)))
    (unless method
      (return-from %dispatch-wire
        (rpc-protocol:encode-error-response
         rpc-protocol:+invalid-request+ "missing method" :id id)))
    (handler-case
        (let ((result (funcall handler method params)))
          (if id
              (rpc-protocol:encode-response result :id id)
              (rpc-protocol:encode-notification "ack" t)))
      (rpc-protocol:rpc-error (c)
        (rpc-protocol:encode-error-response
         (rpc-protocol:rpc-error-code c)
         (or (rpc-protocol:rpc-error-message c) "rpc error")
         :id id :data (rpc-protocol:rpc-error-data c)))
      (error (c)
        (rpc-protocol:encode-error-response
         rpc-protocol:+internal-error+ (format nil "~a" c) :id id)))))

(defun %body-error-wire (condition)
  (rpc-protocol:encode-error-response rpc-protocol:+invalid-request+
                                      (princ-to-string condition)))

(defun make-rpc-sse-app (handler &key (path nil))
  "Clack app: POST JSON-RPC, respond with one SSE event whose data is the reply.
   The body is read first (HTTP-SERVER-PROTOCOL:REQUEST-BODY-TEXT, limit
   *MAX-REQUEST-BODY-BYTES*); a body error answers its status (413, 400, 415)."
  (let ((sse-app (sse-backend-clack:make-sse-app
                  (lambda (env)
                    (let ((wire (%dispatch-wire handler (getf env '%body))))
                      (list (sse-protocol:make-sse-event :event "message" :data wire))))
                  :path path)))
    (lambda (env)
      (if (and path (not (string= (or (getf env :path-info) "/") path)))
          (funcall sse-app env)
          (handler-case
              (funcall sse-app (list* '%body (http-server-protocol:request-body-text env) env))
            (http-server-protocol:request-body-error (c)
              (http-server-protocol:request-body-error-response c)))))))

(defmethod rpc-protocol:backend-rpc-call
    ((transport sse-rpc-transport) method params &key timeout id)
  (unless sse-protocol:*sse-backend*
    (error 'rpc-protocol:rpc-error
           :message "*sse-backend* is nil — load sse-backend-http"
           :code rpc-protocol:+internal-error+))
  (let* ((id (or id (incf (transport-next-id transport))))
         (url (or (transport-url transport)
                  (error 'rpc-protocol:rpc-error
                         :message "sse RPC transport has no :url"
                         :code rpc-protocol:+internal-error+)))
         (conn (apply #'sse-protocol:open-sse url
                      :method :post
                      :content (rpc-protocol:encode-request method params :id id)
                      :headers '(("content-type" . "application/json"))
                      (when timeout (list :timeout timeout)))))
    (unwind-protect
         (let ((ev (sse-protocol:read-sse-event conn)))
           (unless ev
             (error 'rpc-protocol:rpc-error
                    :message "SSE RPC stream ended before a response"
                    :code rpc-protocol:+internal-error+))
           (%raise-rpc (rpc-protocol:decode-message (sse-protocol:sse-event-data ev))))
      (sse-protocol:close-sse conn))))

(defmethod rpc-protocol:backend-rpc-notify
    ((transport sse-rpc-transport) method params)
  (unless sse-protocol:*sse-backend*
    (error 'rpc-protocol:rpc-error
           :message "*sse-backend* is nil — load sse-backend-http"
           :code rpc-protocol:+internal-error+))
  (let ((conn (sse-protocol:open-sse
               (or (transport-url transport)
                   (error 'rpc-protocol:rpc-error
                          :message "sse RPC transport has no :url"
                          :code rpc-protocol:+internal-error+))
               :method :post
               :content (rpc-protocol:encode-notification method params)
               :headers '(("content-type" . "application/json")))))
    (sse-protocol:close-sse conn)
    t))

(defmethod rpc-protocol:backend-rpc-serve
    ((transport sse-rpc-transport) handler &key (host "127.0.0.1") (port 8080)
                                             (path "/"))
  (unless (find-package :sse-backend-clack)
    (asdf:load-system "sse-backend-clack"))
  (funcall (find-symbol "USE-CLACK-SSE-BACKEND" :sse-backend-clack))
  (sse-protocol:serve-sse
   (lambda (env)
     ;; Events only here: a body error becomes a JSON-RPC error event.
     (let ((wire (handler-case
                     (%dispatch-wire handler (http-server-protocol:request-body-text env))
                   (http-server-protocol:request-body-error (c)
                     (%body-error-wire c)))))
       (list (sse-protocol:make-sse-event :event "message" :data wire))))
   :host host :port port :path path))

(use-sse-rpc-transport)
