(in-package #:rpc-backend-sse)

(defclass sse-rpc-transport (rpc-protocol:rpc-transport)
  ((url :initarg :url :initform nil :accessor transport-url)
   (next-id :initform 0 :accessor transport-next-id)))

(defun make-sse-rpc-transport (&key url)
  (make-instance 'sse-rpc-transport :url url))

(defun use-sse-rpc-transport (&key url)
  (setf rpc-protocol:*rpc-transport* (make-sse-rpc-transport :url url)))

(defun %dispatch-wire (handler body)
  "The wire answer to the JSON-RPC BODY (RPC-PROTOCOL-JSON:CLASSIFY-REQUEST, one
request per POST): the response, an \"ack\" notification for a notification, or
the error response. A handler's condition: RPC-PROTOCOL-JSON:ENCODE-CONDITION-RESPONSE."
  (multiple-value-bind (kind msg) (rpc-protocol-json:classify-request body :batch nil)
    (if (eq kind :error)
        msg
        (multiple-value-bind (id has-id) (gethash "id" msg)
          (handler-case
              (let ((result (funcall handler (gethash "method" msg) (gethash "params" msg))))
                (if has-id
                    (rpc-protocol:encode-response result :id id)
                    (rpc-protocol:encode-notification "ack" t)))
            (error (c)
              (rpc-protocol-json:encode-condition-response c :id (and has-id id))))))))

(defun %json-content-type-p (env)
  "True when ENV's Content-Type is application/json (parameters allowed)."
  (let ((value (getf env :content-type)))
    (and (stringp value)
         (let ((type (handler-case (mime-protocol:parse-media-type value)
                       (mime-protocol:mime-parse-error () nil))))
           (and type
                (string-equal "application" (mime-protocol:media-type-type type))
                (string-equal "json" (mime-protocol:media-type-subtype type)))))))

(defun make-rpc-sse-app (handler &key (path nil) allowed-hosts allowed-origins authenticate)
  "Clack app: POST JSON-RPC, respond with one SSE event whose data is the reply.
   Refused before HANDLER runs: another PATH (404), a Host or Origin that does not
   name the server (403; ALLOWED-HOSTS, ALLOWED-ORIGINS as
   MIDDLEWARE-CORS:WRAP-ORIGIN-GUARD), a Content-Type other than application/json
   (415), a body error (HTTP-SERVER-PROTOCOL:REQUEST-BODY-TEXT: 413, 400, 415).
   A body that is not one request object: an error event (-32700 / -32600).
   AUTHENTICATE (0.3.0): a function of the Clack env → principal or NIL, called
   once per request after those checks; HANDLER runs with
   RPC-PROTOCOL:*RPC-PRINCIPAL* bound to its value (NIL without AUTHENTICATE:
   anonymous). NIL is served, not refused: put a gate in front to refuse."
  (let* ((sse-app (sse-backend-clack:make-sse-app
                   (lambda (env)
                     (let ((wire (let ((rpc-protocol:*rpc-principal* (getf env '%principal)))
                                   (%dispatch-wire handler (getf env '%body)))))
                       (list (sse-protocol:make-sse-event :event "message" :data wire))))
                   :path path))
         (guarded (middleware-cors:wrap-origin-guard
                   (lambda (env)
                     (cond ((not (%json-content-type-p env))
                            '(415 (:content-type "text/plain")
                              ("Content-Type must be application/json")))
                           (t
                            (handler-case
                                (let ((body (http-server-protocol:request-body-text env)))
                                  (funcall sse-app
                                           (list* '%body body
                                                  '%principal (and authenticate
                                                                   (funcall authenticate env))
                                                  env)))
                              (http-server-protocol:request-body-error (c)
                                (http-server-protocol:request-body-error-response c))))))
                   :allowed-hosts allowed-hosts :allowed-origins allowed-origins)))
    (lambda (env)
      (if (and path (not (string= (or (getf env :path-info) "/") path)))
          (funcall sse-app env)
          (funcall guarded env)))))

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
           (rpc-protocol-json:response-result (sse-protocol:sse-event-data ev)))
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
                                             (path "/") allowed-hosts allowed-origins
                                             authenticate)
  "Serve MAKE-RPC-SSE-APP (all its checks, AUTHENTICATE included) on HOST:PORT
through HTTP-SERVER-PROTOCOL:SERVE; Hunchentoot when no server backend is bound."
  (unless http-server-protocol:*http-server-backend*
    (asdf:load-system "http-server-backend-hunchentoot")
    (funcall (find-symbol "USE-HUNCHENTOOT-BACKEND" :http-server-backend-hunchentoot)))
  (http-server-protocol:serve (make-rpc-sse-app handler :path path
                                                        :allowed-hosts allowed-hosts
                                                        :allowed-origins allowed-origins
                                                        :authenticate authenticate)
                              :host host :port port))

(use-sse-rpc-transport)
