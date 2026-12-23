#lang racket/base

;; Agent entry point contract (#308): Fulcrum exposes its backend through a
;; Keel operation table, the MCP server is generated from that table, and
;; the agent permission ladder plus the single-writer rule decide what an
;; external agent may do. The checks drive the table directly and then run
;; the real mcp-stdio handshake over pipes, the way an MCP client does.

(require json
         keel/error
         keel/operation
         keel/schema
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

(define (from-app . parts)
  (dynamic-require (apply build-path fulcrum-root "app" parts) #f))
(define writer-busy?
  (dynamic-require (build-path fulcrum-root "app" "core" "writer.rkt") 'exn:fail:writer-busy?))

(define table (dynamic-require (build-path fulcrum-root "app" "agent" "operations.rkt")
                               'operations))
(define read-table (dynamic-require (build-path fulcrum-root "app" "agent" "operations.rkt")
                                    'read-operations))
(define policy (dynamic-require (build-path fulcrum-root "app" "agent" "policy.rkt") #f))
(define boot! (dynamic-require (build-path fulcrum-root "app" "backend.rkt") 'boot!))
(define current-settings (dynamic-require (build-path fulcrum-root "app" "backend.rkt") 'current-settings))
(define settings-set! (dynamic-require (build-path fulcrum-root "app" "core" "settings.rkt") 'settings-set!))
(define agent-grants (dynamic-require (build-path fulcrum-root "app" "agent" "policy.rkt") 'agent-grants))
(define current-agent-grants (dynamic-require (build-path fulcrum-root "app" "agent" "policy.rkt") 'current-agent-grants))
(define current-writer-role (dynamic-require (build-path fulcrum-root "app" "core" "writer.rkt") 'current-writer-role))
(define claim-writer-lease! (dynamic-require (build-path fulcrum-root "app" "core" "writer.rkt") 'claim-writer-lease!))
(define release-writer-lease! (dynamic-require (build-path fulcrum-root "app" "core" "writer.rkt") 'release-writer-lease!))
(define desktop-holds-writer-lease? (dynamic-require (build-path fulcrum-root "app" "core" "writer.rkt") 'desktop-holds-writer-lease?))
(define write-json-atomic! (dynamic-require (build-path fulcrum-root "app" "core" "store.rkt") 'write-json-atomic!))

(void (boot!))
(define manager (current-settings))

;; ---- the table: read operations and ladder-gated write operations -------

(check-equal? (operation-table-names read-table) '("clipboard-history" "search"))
(check-equal? (operation-table-names table)
              '("clipboard-history" "run-action" "search" "snippet-save"))
(for ([name (in-list '("clipboard-history" "search"))])
  (check-eq? (operation-permission (lookup-operation table name)) 'read))
(for ([name (in-list '("run-action" "snippet-save"))])
  (check-eq? (operation-permission (lookup-operation table name)) 'write))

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

;; ---- the permission ladder, from the settings -----------------------------

;; Off by default: nothing is granted, and a write call is refused with a
;; message that names the switch.
(check-equal? (hash-count (agent-grants manager)) 0)
(define refused (call-operation table "run-action" (hash "id" "app.launch" "arg" "Notes")))
(check-false (call-result-ok? refused))
(check-equal? (app-error-code (call-result-value refused)) "not-authorized")
(check-true (regexp-match? (regexp-quote "run actions")
                           (app-error-message (call-result-value refused))))

(settings-set! manager 'mcp-enabled #t)
(define read-only-grants (agent-grants manager))
(check-equal? (sort (hash-keys read-only-grants) string<?) '("clipboard-history" "search"))

;; The actions switch alone does not grant a write tool: each must be named.
(settings-set! manager 'mcp-allow-actions #t)
(check-equal? (sort (hash-keys (agent-grants manager)) string<?)
              '("clipboard-history" "run-action" "search" "snippet-save"))
(settings-set! manager 'mcp-tools "search, run-action")
(check-equal? (sort (hash-keys (agent-grants manager)) string<?) '("run-action" "search"))

;; With a grant, a write call runs — but only for the actions an agent may
;; run, and only when no desktop app owns the data files.
(parameterize ([current-agent-grants (agent-grants manager)])
  (define not-runnable
    (call-operation table "run-action" (hash "id" "calc.copy" "arg" "144")))
  (check-equal? (app-error-code (call-result-value not-runnable)) "not-agent-runnable")

  (define ungranted
    (call-operation table "snippet-save" (hash "name" "Sig" "keyword" ";sig" "text" "Cheers")))
  (check-equal? (app-error-code (call-result-value ungranted)) "not-authorized")

  ;; ---- the single-writer rule --------------------------------------------
  ;; While the desktop app holds the writer lease, an MCP write is refused
  ;; with writer-busy and the file is left alone.
  (check-true (claim-writer-lease! 'desktop))
  (check-true (desktop-holds-writer-lease?))
  (define snippet-path (build-path root "snippets.json"))
  (define before (and (file-exists? snippet-path) (file->string snippet-path)))
  (parameterize ([current-writer-role 'mcp]
                 [current-agent-grants (hash "snippet-save" #t)])
    (define busy
      (call-operation table "snippet-save" (hash "name" "Sig" "keyword" ";sig" "text" "Cheers")))
    (check-equal? (app-error-code (call-result-value busy)) "writer-busy")
    (check-exn writer-busy?
               (lambda () (write-json-atomic! snippet-path (hash 'probe 1)))))
    ;; A reader never writes: the call returns and nothing changes.
    (parameterize ([current-writer-role 'reader])
      (write-json-atomic! snippet-path (hash 'probe 2))
      (check-equal? (and (file-exists? snippet-path) (file->string snippet-path)) before)))
  (release-writer-lease! 'desktop)
  (check-false (desktop-holds-writer-lease?))

  ;; Without the desktop app, the MCP server takes the lease for the write
  ;; and gives it back.
  (parameterize ([current-writer-role 'mcp])
    (define saved
      (call-operation table "snippet-save" (hash "name" "Sign" "keyword" ";sig" "text" "Cheers")))
    (check-false (call-result-ok? saved))      ; not in the grant list above
    (parameterize ([current-agent-grants (hash "snippet-save" #t)])
      (define ok (call-operation table "snippet-save"
                                 (hash "name" "Sign" "keyword" ";sig" "text" "Cheers")))
      (check-true (call-result-ok? ok))
      (check-true (string? (call-result-value ok)))
      (check-true (> (string-length (call-result-value ok)) 0)))
    (check-false (file-exists? (build-path root "writer-lease.json"))
                 "the MCP server must give the lease back after a write"))

;; ---- MCP: the real server over pipes --------------------------------------

(define mcp-stdio/operations (dynamic-require 'mcp-stdio/operations 'tools-from-operations))
(define serve (dynamic-require 'mcp-stdio 'serve))
(define (tools-for grants)
  (mcp-stdio/operations table #:allowed? (lambda (op)
                                           (hash-ref grants (schema-command-name (operation-command op)) #f))))

(define-values (client->server-in client->server-out) (make-pipe))
(define-values (server->client-in server->client-out) (make-pipe))
(void (thread (lambda ()
                (parameterize ([current-agent-grants read-only-grants]
                               [current-writer-role 'mcp])
                  (serve #:name "fulcrum-test" #:version "0"
                         #:tools (tools-for read-only-grants)
                         #:in client->server-in
                         #:out server->client-out)))))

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

;; Only granted tools are listed: the write tools stay hidden.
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

;; An ungranted tool is not callable at all: the protocol refuses it
;; before any handler runs.
(define blocked (request "tools/call" (hasheq 'name "run-action"
                                             'arguments (hasheq 'id "calc.copy" 'arg "144"))))
(check-equal? (hash-ref (hash-ref blocked 'error) 'code) -32602)

;; ---- the server's own startup decision --------------------------------------

;; With the server switched off, the process explains and exits with 2
;; instead of serving an empty tool list.
(define run-mcp! (dynamic-require (build-path fulcrum-root "app" "mcp.rkt") 'run-mcp!))
(settings-set! manager 'mcp-enabled #f)
(define exited-with (box #f))
(define said (box ""))
(parameterize ([current-writer-role 'reader])
  (run-mcp! #:exit (lambda (code) (set-box! exited-with code))
            #:err (lambda (fmt . args) (set-box! said (apply format fmt args)))))
(check-equal? (unbox exited-with) 2)
(check-true (regexp-match? #px"switched off" (unbox said)))

(settings-set! manager 'mcp-enabled #t)
(settings-set! manager 'mcp-tools "nothing-here")
(parameterize ([current-writer-role 'reader])
  (run-mcp! #:exit (lambda (code) (set-box! exited-with code))
            #:err (lambda (fmt . args) (set-box! said (apply format fmt args)))))
(check-equal? (unbox exited-with) 2)
(check-true (regexp-match? #px"names no tool" (unbox said)))
