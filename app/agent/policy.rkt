#lang racket/base

;; Which MCP tools an external agent may use, decided from Fulcrum's
;; settings — the permission ladder for the agent entry point (#308):
;;
;;   level 1  read    search, clipboard-history      needs `mcp-enabled`
;;   level 2  write   run-action, snippet-save       needs `mcp-allow-actions`
;;                                                   as well, and the tool
;;                                                   named in `mcp-tools`
;;
;; Every level is off until the user turns it on; `mcp-tools` narrows any
;; level to the named tools (empty keeps the reading tools). A call that
;; was not granted is refused with `not-authorized` and a message that
;; says which switch to flip, so an agent can tell the user what to do.

(require keel/value
         racket/string
         "../core/settings.rkt")

(provide read-tools
         write-tools
         agent-grants
         current-agent-grants
         agent-may?
         require-grant!)

(define read-tools '("clipboard-history" "search"))
(define write-tools '("run-action" "snippet-save"))

(define (parse-tool-list text)
  (filter (lambda (s) (not (string=? s "")))
          (map string-trim (string-split text ","))))

;; The granted tool names for the settings in `manager`.
(define (agent-grants manager)
  (define granted (parse-tool-list (settings-get manager 'mcp-tools)))
  (define (allowed? name) (or (null? granted) (member name granted)))
  (if (settings-get manager 'mcp-enabled)
      (for*/hash ([name (in-list (if (settings-get manager 'mcp-allow-actions)
                                     (append read-tools write-tools)
                                     read-tools))]
                  #:when (allowed? name))
        (values name #t))
      (hash)))

;; The server publishes the grants here once after boot; handlers ask
;; `agent-may?` so a call that bypasses tools/list is still refused.
(define current-agent-grants (make-parameter (hash)))

(define (agent-may? name)
  (hash-ref (current-agent-grants) name #f))

(define (grant-hint name)
  (if (member name write-tools)
      (string-append "Fulcrum does not let external agents run actions yet. "
                     "Turn on \"Let external agents run actions\" and name this tool "
                     "in the tools list under Fulcrum Settings > Privacy > External agents.")
      (string-append "Fulcrum's MCP server is off for external agents. "
                     "Turn on \"Let external agents read Fulcrum\" under Fulcrum Settings > Privacy > External agents.")))

(define (require-grant! name thunk)
  (if (agent-may? name)
      (thunk)
      (make-app-error "not-authorized"
                      (grant-hint name)
                      (hash "tool" name))))
