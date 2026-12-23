#lang racket/base

;; Fulcrum's MCP server: a stdio JSON-RPC process an MCP client launches
;; next to the desktop app. It boots the production backend wiring against
;; the installed app's data directory and exposes Fulcrum's operation
;; table as tools, filtered by the agent permission ladder (agent/
;; policy.rkt) decided from the user's settings. The desktop app and the
;; server may run at the same time; the server reads freely and writes
;; only under the single-writer rule (core/writer.rkt).
;;
;; Point an MCP client at the executable shipped in the app bundle (see
;; docs/mcp.md for the per-platform path):
;;
;;   { "mcpServers": { "fulcrum": { "command": "<path to fulcrum-mcp>" } } }
;;
;; stdout carries protocol frames only; diagnostics go to stderr. When
;; the user has not switched the server on, the process prints why and
;; exits with code 2 instead of pretending to serve.

(require keel/operation
         keel/schema
         mcp-stdio
         mcp-stdio/operations
         "backend.rkt"
         "agent/operations.rkt"
         "agent/policy.rkt"
         "core/settings.rkt"
         "core/writer.rkt")

(provide mcp-tools
         run-mcp!)

(define mcp-off-message
  "fulcrum-mcp: external agents are switched off. Turn on \"Let external agents read Fulcrum\" under Fulcrum Settings > Privacy > External agents, then restart the MCP client.")

(define no-tools-message
  "fulcrum-mcp: the tools list under Fulcrum Settings > Privacy > External agents names no tool this server offers. Add search, clipboard-history, run-action or snippet-save.")

;; Boot as a reader (no cache writes, no plugin processes, no file
;; scanner): the desktop app owns all of those.
(define (boot-reader!)
  (parameterize ([current-writer-role 'reader])
    (boot! #:role 'mcp)))

;; The tools the current settings grant, in the order mcp-stdio lists
;; them (by operation name).
(define (mcp-tools manager)
  (define grants (agent-grants manager))
  (tools-from-operations
   operations
   #:allowed? (lambda (operation)
                (hash-ref grants (operation-name operation) #f))))

(define (operation-name operation)
  (schema-command-name (operation-command operation)))

(define (run-mcp! #:exit [exit exit] #:err [err eprintf])
  (boot-reader!)
  (define manager (current-settings))
  (define grants (agent-grants manager))
  (cond
    [(not (settings-get manager 'mcp-enabled)) (err "~a\n" mcp-off-message) (exit 2)]
    [(zero? (hash-count grants)) (err "~a\n" no-tools-message) (exit 2)]
    [else
     ;; Handlers consult the grants too, so a tools/call for a tool that
     ;; was not listed is refused with not-authorized rather than run.
     (current-agent-grants grants)
     (current-writer-role 'mcp)
     (serve #:name "fulcrum"
            #:version app-version
            #:tools (mcp-tools manager))]))

(module+ main
  (run-mcp!))
