# rpc-backend-sse

SSE JSON-RPC transport for rpc-protocol.

Part of [cl-stack](https://github.com/egao1980/cl-stack) agent-wire ([brief](https://github.com/egao1980/cl-stack/blob/main/docs/capabilities/agent-wire.md)).

```lisp
(asdf:load-system "rpc-backend-sse")

;; POST JSON-RPC, reply is one SSE data: event
(rpc-protocol:rpc-call "echo" "hi"
  :transport (rpc-backend-sse:make-sse-rpc-transport
              :url "http://127.0.0.1:8080/rpc"))
```

Live tests (loopback Hunchentoot, client on http-backend-async × libuv) are part of the test suite: `cl-repo test`.

CI: canned [`cl-repository`](https://github.com/egao1980/cl-repository) (`test-system.yml` / `setup-client` + `ci`). Deps from `ghcr.io/egao1980/cl-systems`.

## Server checks (0.2.0)

`make-rpc-sse-app` (and `rpc-serve` on this transport) refuse before the handler runs: Host / Origin not naming the server, 403 ([middleware-cors](https://github.com/egao1980/middleware-cors) `wrap-origin-guard`; `:allowed-hosts`, `:allowed-origins`); Content-Type not `application/json`, 415. A body that is not one request object gets an error event (-32700 / -32600, `rpc-protocol-json:classify-request`); a handler error other than `rpc-error` is -32603 "internal error". The client signals `rpc-error` for any bad reply.

## Who is calling (0.3.0)

`:authenticate` on `make-rpc-sse-app` and `rpc-serve`: a function of the Clack env → principal or `NIL`, called once per request after the checks above. The handler runs with `rpc-protocol:*rpc-principal*` bound to that value. `NIL` (or no `:authenticate`) = anonymous; the call is still served. To refuse callers, put a gate in front of the app.

## Changes

- 0.3.1: the 415 check is `http-server-protocol:request-body-text :require-type` (415 answer from `request-body-error-response`); own content-type helper and the mime-protocol dependency gone (#20). Needs http-server-protocol 0.10.0.
- 0.3.0: `:authenticate` binds `rpc-protocol:*rpc-principal*` around the handler (#17, rpc-protocol#10). Needs rpc-protocol 0.3.0.
- 0.2.0: Host / Origin guard and Content-Type check (#14); shared request checks, internal error text hidden (#15); `rpc-serve` serves `make-rpc-sse-app`; client replies through `rpc-protocol-json:response-result`. Breaking: in-process callers must send Host and `Content-Type: application/json`.

## License

MIT
