#lang racket/base

;; Shared file-path spelling rules for the file-search pipeline.
;;
;; Windows paths arrive in two spellings: the catalog walker stores native
;; backslashes, while Windows Search (SYSTEMINDEX) file: URLs decode to
;; forward slashes. Without one canonical spelling the same file occupies
;; two index rows, paints twice in the results, never matches reconcile's
;; backslash prefix scans, and explorer.exe cannot open the slash form.
;; POSIX paths keep their slashes: on macOS/Linux a backslash is a legal
;; filename character, never a separator.

(require racket/list racket/string)

(provide portable-file-name path-parts spread-drive-hits
         windows-path-form?
         normalize-file-path
         file-path-key)

;; A drive-absolute path (any letter, not a fixed C:/D: list) or a UNC
;; share in either separator spelling.
(define (windows-path-form? path)
  (or (regexp-match? #rx"^[A-Za-z]:" path)
      (string-prefix? path "//")
      (string-prefix? path "\\\\")))

(define (normalize-file-path path)
  (if (windows-path-form? path)
      (string-replace path "/" "\\")
      path))

;; Identity for deduplication: Windows paths are case-insensitive, POSIX
;; paths are not. Separators are already canonical after normalize-file-path.
(define (file-path-key path)
  (if (windows-path-form? path)
      (string-foldcase path)
      path))

;; Only reorder slots belonging to the same filename. A second drive's
;; main.c should precede repeated copies even for "main" or "ain", without
;; promoting a different, lower-ranked filename above an exact match.
(define (spread-drive-hits hits)
  (define (name hit) (string-foldcase (car hit)))
  (define by-name (make-hash))
  (for ([group (in-list (group-by name hits))] #:when (pair? (cdr group)))
    (define seen (make-hash))
    (define-values (first rest)
      (partition
       (lambda (hit)
         (define path (cdr hit))
         (and (regexp-match? #px"^[A-Za-z]:[/\\\\]" path)
              (let ([drive (char-upcase (string-ref path 0))])
                (and (not (hash-ref seen drive #f))
                     (begin (hash-set! seen drive #t) #t)))))
       group))
    (when (> (hash-count seen) 1)
      (hash-set! by-name (name (car group)) (append first rest))))
  (if (hash-empty? by-name)
      hits
      (for/list ([hit (in-list hits)])
        (define key (name hit))
        (define pending (hash-ref by-name key #f))
        (cond
          [pending (hash-set! by-name key (cdr pending)) (car pending)]
          [else hit]))))

;; Decide by the input spelling. Tests and OS providers can supply either
;; spelling on any host. A POSIX basename may itself contain backslashes.
(define (path-parts path)
  (regexp-split (if (windows-path-form? path) #px"[/\\\\]+" #px"/+") path))

(define (portable-file-name path)
  (last (path-parts path)))
