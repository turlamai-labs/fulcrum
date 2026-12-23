#lang racket/base

;; The single-writer rule for Fulcrum's data files.
;;
;; The desktop app and the MCP server (app/mcp.rkt) can run at the same
;; time and both open the same data directory. Two processes writing one
;; JSON file is how a snippet or a settings change disappears, so exactly
;; one of them may write: the process that holds the writer lease — a
;; small file in the data directory naming the holder's pid and role.
;;
;; Roles, selected through `current-writer-role`:
;;
;;   desktop  the native app. Writes unconditionally and claims the lease
;;            at boot, so a lease left by a crashed instance is taken over.
;;   mcp      the MCP server. Reads freely; each write first takes the
;;            lease, which fails while the desktop app is alive, and the
;;            write is refused with a readable error (exn:fail:writer-busy).
;;   reader   a process that must not touch data files at all (the MCP
;;            server while it boots: index caches belong to the desktop).
;;            Writes are skipped, with a note on stderr.
;;
;; store.rkt calls `call-with-data-write` around every atomic JSON write,
;; which is the one choke point all stores already go through.

(require json
         racket/os
         racket/port
         racket/system
         "paths.rkt")

(provide current-writer-role
         exn:fail:writer-busy?
         writer-busy-message
         writer-lease-path
         claim-writer-lease!
         release-writer-lease!
         desktop-holds-writer-lease?
         call-with-data-write)

(define current-writer-role (make-parameter 'desktop))

(struct exn:fail:writer-busy exn:fail ())

(define writer-busy-message
  "Fulcrum desktop is running and owns the data files; the MCP server does not write while the desktop app is open. Quit Fulcrum, then retry.")

(define (writer-lease-path)
  (build-path (data-dir) "writer-lease.json"))

;; A lease names a pid; a pid that no longer exists means the holder
;; crashed or the machine restarted, and the lease is stale.
(define (pid-alive? pid)
  (case (system-type 'os)
    [(windows)
     (define out
       (with-output-to-string
         (lambda ()
           (define tasklist (find-executable-path "tasklist"))
           (when tasklist
             (with-handlers ([exn:fail? (lambda (_) (void))])
               (system* tasklist "/FI" (format "PID eq ~a" pid) "/NH" "/FO" "CSV"))))))
     (regexp-match? (regexp-quote (format "\"~a\"" pid)) out)]
    ;; `system` yields #t exactly when the command exits 0.
    [else (system (format "/bin/kill -0 ~a 2>/dev/null" pid))]))

(define (read-lease)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (with-input-from-file (writer-lease-path)
      (lambda ()
        (define value (read-json))
        (and (hash? value) value)))))

;; The live lease holder as (cons pid role), or #f when nobody holds it.
;; A stale lease file is removed on sight.
(define (live-lease)
  (define raw (read-lease))
  (define pid (and raw (hash-ref raw 'pid #f)))
  (define role (and raw (hash-ref raw 'role #f)))
  (define role-sym (and (string? role) (string->symbol role)))
  (if (and (exact-integer? pid) role-sym (pid-alive? pid))
      (cons pid role-sym)
      (begin
        (with-handlers ([exn:fail? (lambda (_) (void))])
          (when (file-exists? (writer-lease-path)) (delete-file (writer-lease-path))))
        #f)))

(define (write-lease! role)
  (ensure-data-dir!)
  (call-with-output-file (writer-lease-path)
    #:exists 'truncate/replace
    (lambda (out)
      (write-json (hasheq 'pid (getpid) 'role (symbol->string role)) out)
      (newline out))))

;; Take the lease for `role`. The desktop app always ends up holding it:
;; it waits briefly for an MCP write in flight, then takes over. The MCP
;; server gets it only when no live holder exists.
(define (claim-writer-lease! role)
  (define attempts (if (eq? role 'desktop) 10 1))
  (let loop ([n attempts])
    (define holder (live-lease))
    (cond
      [(not holder) (write-lease! role) #t]
      [(and (eq? role 'desktop) (eq? (cdr holder) 'mcp))
       (if (> n 1) (begin (sleep 0.2) (loop (sub1 n))) (begin (write-lease! role) #t))]
      [(eq? role 'desktop) (write-lease! role) #t]
      [else #f])))

(define (release-writer-lease! role)
  (define holder (live-lease))
  (when (and holder
             (eq? (cdr holder) role)
             (= (car holder) (getpid)))
    (with-handlers ([exn:fail? (lambda (_) (void))])
      (delete-file (writer-lease-path)))))

(define (desktop-holds-writer-lease?)
  (define holder (live-lease))
  (and holder (eq? (cdr holder) 'desktop) #t))

;; Run `write` under the role's rule. `path` is only for diagnostics.
(define (call-with-data-write path write)
  (case (current-writer-role)
    [(desktop) (write)]
    [(reader)
     (eprintf "fulcrum: the desktop app owns ~a; write skipped\n" path)
     (void)]
    [(mcp)
     (if (claim-writer-lease! 'mcp)
         (dynamic-wind void write (lambda () (release-writer-lease! 'mcp)))
         (raise (exn:fail:writer-busy
                 (format "writer-busy: ~a" writer-busy-message)
                 (current-continuation-marks))))]))
