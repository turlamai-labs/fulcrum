#lang racket/base

;; Fulcrum's operation table: the agent-facing contract over the same backend
;; the native hosts drive. Every operation is a thin adapter over a backend
;; function; business rules stay in app/core and app/backend.rkt. The table
;; feeds both entry points the family policy requires — a CLI through
;; keel/cli and an MCP server through mcp-stdio — so one declaration fixes
;; names, parameter types, result types and permissions for both.
;;
;; Permissions follow the agent ladder (policy.rkt): `read` tools need the
;; MCP server switched on; `write` tools (run-action, snippet-save) need
;; the actions switch and a per-tool grant as well, and every write goes
;; through the single-writer rule (core/writer.rkt).

(require keel/operation
         keel/schema
         keel/value
         racket/string
         "../backend.rkt"
         "../core/writer.rkt"
         "policy.rkt")

(provide Row
         fulcrum-schema
         row->app-value
         agent-runnable?
         read-operations
         operations)

;; One launcher result row: the same eight columns the RVT1 wire carries
;; (id title subtitle kind arg icon hint badge). `id` is the action a
;; run-action call would take; `arg` is that action's payload.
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

;; ---- read operations -------------------------------------------------------

(define read-operation-list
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
      (rows->app-value (backend-clipboard-history (hash-ref input "query" "")))))))

;; ---- write operations ------------------------------------------------------

;; The actions an external agent may run: launch an application or open a
;; quicklink, both taken from a `search` row's id and arg. Everything else
;; the backend can run (settings, AI, plugins, updates, system commands,
;; window tiling) stays behind the native panel.
(define (agent-runnable? id)
  (and (member id '("app.launch" "link.open")) #t))

;; The read-only table (what an agent gets before the actions switch).
(define read-operations
  (make-operation-table read-operation-list fulcrum-schema))

;; A write the desktop app would not allow comes back as a readable
;; `writer-busy` error instead of an exception.
(define (with-writer-guard thunk)
  (with-handlers ([exn:fail:writer-busy?
                   (lambda (_) (make-app-error "writer-busy" writer-busy-message (hash)))])
    (thunk)))

(define not-authorized-hint
  "Turn the agent switches on under Fulcrum Settings > Privacy > External agents.")

(define write-operations
  (list
   (make-operation
    'run-action
    (list (schema-parameter 'id String)
          (schema-parameter 'arg (optional-type String)))
    String
    '("not-authorized" "not-agent-runnable" "writer-busy")
    #:description
    "Run one launcher action from a search row: launch an installed app
(id \"app.launch\") or open a quicklink (id \"link.open\"). Other actions
are refused. Refused while the Fulcrum desktop app is open, because it owns
the data files."
    #:permission 'write
    #:handler
    (lambda (input)
      (define id (hash-ref input "id"))
      (define arg (hash-ref input "arg" ""))
      (require-grant!
       "run-action"
       (lambda ()
         (if (agent-runnable? id)
             (with-writer-guard (lambda () (run-action id arg)))
             (make-app-error "not-agent-runnable"
                             "This action is not available to external agents; only app.launch and link.open are."
                             (hash "id" id)))))))
   (make-operation
    'snippet-save
    (list (schema-parameter 'name String)
          (schema-parameter 'keyword String)
          (schema-parameter 'text String))
    String
    '("not-authorized" "writer-busy")
    #:description
    "Save a new snippet (name, expansion keyword, text) and return its id.
Refused while the Fulcrum desktop app is open, because it owns the data files."
    #:permission 'write
    #:handler
    (lambda (input)
      (require-grant!
       "snippet-save"
       (lambda ()
         (with-writer-guard
          (lambda ()
            (backend-snippet-save "" (hash-ref input "name")
                                  (hash-ref input "keyword") (hash-ref input "text"))))))))))

(define operations
  (make-operation-table (append read-operation-list write-operations) fulcrum-schema))
