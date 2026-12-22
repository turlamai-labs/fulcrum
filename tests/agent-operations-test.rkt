#lang racket/base

;; Agent entry point contract (#308): Fulcrum exposes its backend through a
;; Keel operation table, and the MCP server is generated from that table. The
;; checks drive the table directly and then run the real mcp-stdio handshake
;; over pipes, the way an MCP client does over stdio.

(require json
         keel/error
         keel/operation
         rackunit
         racket/file
         racket/list
         racket/path
         racket/port
         racket/string)

;; raco test runs from the project root or from tests/; find the root by
;; looking for the app collection.
(define test-dir (or (current-load-relative-directory) (current-directory)))
(define fulcrum-root
  (if (directory-exists? (build-path test-dir "app"))
      (simplify-path test-dir)
      (simplify-path (build-path test-dir ".."))))

;; The data directory must be redirected before app/core/paths.rkt loads;
;; the operations module pulls the backend in with it.
(define root (make-temporary-file "fulcrum-agent-~a" 'directory))
(environment-variables-set! (current-environment-variables)
                            #"FULCRUM_DATA_DIR"
                            (string->bytes/utf-8 (path->string root)))

(define table (dynamic-require (build-path fulcrum-root "app" "agent" "operations.rkt")
                               'read-operations))
(define boot! (dynamic-require (build-path fulcrum-root "app" "backend.rkt") 'boot!))
(void (boot!))

;; ---- the table: read-only operations over the booted backend ------------

(check-equal? (operation-table-names table) '("clipboard-history" "search"))
(for ([name (in-list (operation-table-names table))])
  (check-eq? (operation-permission (lookup-operation table name)) 'read))

(define calc
  (call-operation table "search" (hash "query" "12*12")))
(check-true (call-result-ok? calc))
(define calc-row (findf (lambda (row) (string=? (hash-ref row "id") "calc.copy"))
                        (call-result-value calc)))
(check-true (and calc-row #t) "calculator row missing from search results")
(check-equal? (hash-ref calc-row "title") "144")
(check-equal? (hash-ref calc-row "kind") "Calculator")

;; Keel validates before the handler runs, so a wrong type never reaches
;; the engine.
(define bad (call-operation table "search" (hash "query" 12)))
(check-false (call-result-ok? bad))
(check-equal? (app-error-code (call-result-value bad)) "invalid-args")

;; The optional query defaults to listing recent history.
(define history (call-operation table "clipboard-history" (hash)))
(check-true (call-result-ok? history))
(check-equal? (call-result-value history) '())

;; A write RPC exists in the backend but not in the table.
(define missing (call-operation table "run-action" (hash "id" "calc.copy" "arg" "144")))
(check-false (call-result-ok? missing))
(check-equal? (app-error-code (call-result-value missing)) "unknown-operation")

;; ---- MCP: the real server over pipes --------------------------------------

(define mcp-stdio/operations (dynamic-require 'mcp-stdio/operations 'tools-from-operations))
(define serve (dynamic-require 'mcp-stdio 'serve))
(define tools (mcp-stdio/operations table #:allowed?
                                   (lambda (op) (eq? (operation-permission op) 'read))))

(define-values (client->server-in client->server-out) (make-pipe))
(define-values (server->client-in server->client-out) (make-pipe))
(void (thread (lambda () (serve #:name "fulcrum-test" #:version "0" #:tools tools
                                     #:in client->server-in
                                     #:out server->client-out))))

(define next-id (box 0))
(define (send! object)
  (write-json object client->server-out)
  (newline client->server-out)
  (flush-output client->server-out))
(define (reply)
  (unless (sync/timeout 30 server->client-in)
    (fail "no MCP reply within 30s"))
  (define line (read-line server->client-in))
  (define message (with-handlers ([exn:fail? (lambda (_) #f)]) (string->jsexpr line)))
  (unless (hash? message) (fail "non-JSON MCP reply: ~a" line))
  message)
(define (request method params)
  (define id (begin0 (unbox next-id) (set-box! next-id (add1 (unbox next-id)))))
  (send! (hasheq 'jsonrpc "2.0" 'id id 'method method 'params params))
  (define message (reply))
  (check-equal? (hash-ref message 'id) id)
  message)
(define (result-text message)
  (define result (hash-ref message 'result))
  (define content (hash-ref result 'content))
  (hash-ref (car content) 'text))

;; Handshake: initialize, then the initialized notification, then discovery.
(define init (request "initialize" (hasheq 'protocolVersion "2024-11-05"
                                          'capabilities (hasheq)
                                          'clientInfo (hasheq 'name "test" 'version "0"))))
(check-equal? (hash-ref (hash-ref init 'result) 'protocolVersion) "2024-11-05")
(send! (hasheq 'jsonrpc "2.0" 'method "notifications/initialized" 'params (hasheq)))

(define listed (request "tools/list" (hasheq)))
(define tool-list (hash-ref (hash-ref listed 'result) 'tools))
(check-equal? (map (lambda (t) (hash-ref t 'name)) tool-list) '("clipboard-history" "search"))
(define search-schema
  (hash-ref (findf (lambda (t) (string=? (hash-ref t 'name) "search")) tool-list)
            'inputSchema))
(check-equal? (hash-ref search-schema 'required) '("query"))

;; The product's acceptance scenario through MCP: 12*12 answers 144 as the
;; same JSON row contract the table declares.
(define called (request "tools/call" (hasheq 'name "search" 'arguments (hasheq 'query "12*12"))))
(define rows (with-input-from-string (result-text called) (lambda () (read-json))))
(define mcp-calc-row (findf (lambda (row) (string=? (hash-ref row 'id) "calc.copy")) rows))
(check-equal? (hash-ref mcp-calc-row 'title) "144")
(check-equal? (hash-ref mcp-calc-row 'kind) "Calculator")

;; Keel errors surface as MCP tool errors carrying the same code.
(define invalid (request "tools/call" (hasheq 'name "search" 'arguments (hasheq 'query 12))))
(define invalid-result (hash-ref invalid 'result))
(check-true (hash-ref invalid-result 'isError))
(define invalid-body
  (with-input-from-string (hash-ref (car (hash-ref invalid-result 'content)) 'text)
    (lambda () (read-json))))
(check-equal? (hash-ref invalid-body 'code) "invalid-args")

;; Nothing outside the table is callable: the backend's write RPC is not an
;; MCP tool and fails at the protocol level, never reaching run-action.
(define blocked (request "tools/call" (hasheq 'name "run-action"
                                             'arguments (hasheq 'id "calc.copy" 'arg "144"))))
(check-equal? (hash-ref (hash-ref blocked 'error) 'code) -32602)
