#lang racket/base

;; Fulcrum's MCP server: a stdio JSON-RPC process an MCP client launches
;; next to the desktop app. It boots the production backend wiring against
;; the installed app's data directory and exposes Fulcrum's read operations
;; as tools, generated from the operation table so the CLI and MCP entry
;; points can never drift apart (#308).
;;
;; Point an MCP client at it:
;;
;;   { "mcpServers": { "fulcrum": { "command": "racket",
;;                                  "args": ["scripts/mcp/server.rkt"] } } }
;;
;; stdout carries protocol frames only; diagnostics go to stderr through
;; mcp-stdio's log port. Write operations stay unexposed until the FPP2
;; permission ladder lands.

(require keel/operation
         mcp-stdio
         mcp-stdio/operations
         "../../app/backend.rkt"
         "../../app/agent/operations.rkt")

(boot!)
(serve #:name "fulcrum"
       #:version app-version
       #:tools (tools-from-operations
                read-operations
                #:allowed? (lambda (operation)
                             (eq? (operation-permission operation) 'read))))
