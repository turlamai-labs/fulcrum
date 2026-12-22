#lang racket/base

;; Fulcrum's operation table: the agent-facing contract over the same backend
;; the native hosts drive. Every operation is a thin adapter over a backend
;; function; business rules stay in app/core and app/backend.rkt. The table
;; feeds both entry points the family policy requires — a CLI through
;; keel/cli and an MCP server through mcp-stdio — so one declaration fixes
;; names, parameter types, result types and permissions for both.
;;
;; Slice 1 (#308): read-only operations only. Write operations (run-action,
;; snippet save, settings) join behind the FPP2 permission ladder.

(require keel/operation
         keel/schema
         keel/value
         racket/string
         "../backend.rkt")

(provide Row
         fulcrum-schema
         row->app-value
         read-operations)

;; One launcher result row: the same eight columns the RVT1 wire carries
;; (id title subtitle kind arg icon hint badge). `id` is the action a future
;; run-operation would take; `arg` is that action's payload.
(define Row
  (schema-record
   'Row
   (list (schema-field 'id String)
         (schema-field 'title String)
         (schema-field 'subtitle String)
         (schema-field 'kind String)
         (schema-field 'arg String)
         (schema-field 'icon String)
         (schema-field 'hint String)
         (schema-field 'badge String))))

(define fulcrum-schema
  (make-app-schema "fulcrum" 1 #:records (list Row)))

(define (row->app-value row)
  (define names '(id title subtitle kind arg icon hint badge))
  (for/hash ([name (in-list names)]
             [column (in-list row)])
    (values (symbol->string name) column)))

(define (rows->app-value rows)
  (map row->app-value rows))

(define read-operations
  (make-operation-table
   (list
    (make-operation
     'search
     (list (schema-parameter 'query String))
     (list-type (reference-type 'Row))
     #:description
     "Search the local launcher index: installed apps, clipboard history,
snippets, quicklinks, inline arithmetic and unit or date conversions.
Returns the ranked rows the launcher panel would show."
     #:permission 'read
     #:handler
     (lambda (input)
       (define query (hash-ref input "query"))
       (if (equal? (string-trim query) "")
           '()
           (rows->app-value (backend-search query)))))
    (make-operation
     'clipboard-history
     (list (schema-parameter 'query (optional-type String)))
     (list-type (reference-type 'Row))
     #:description
     "Read the on-device clipboard history Fulcrum records locally. An empty
or missing query lists the most recent rows; a query filters them. Sensitive
rows stay masked, exactly as in the native panel."
     #:permission 'read
     #:handler
     (lambda (input)
       (rows->app-value (backend-clipboard-history (hash-ref input "query" ""))))))
   fulcrum-schema))
