#lang racket/base
;; Developer-only comparison; never feed stale shadow results to the UI.
(require racket/list racket/string
         "file-index.rkt" "file-index-snapshot.rkt" "files.rkt"
         "path-normalize.rkt")
(provide (struct-out index-comparison) compare-file-index-query)
(struct index-comparison (status sqlite-hits segment-hits missing extra
                                 sqlite-ms segment-ms) #:transparent)
(define (path-hit path)
  (define name
    (last (regexp-split (if (windows-path-form? path) #px"[/\\\\]+" #rx"/") path)))
  (cons name path))
(define (keys hits)
  (remove-duplicates (map (lambda (hit) (file-path-key (cdr hit))) hits) string=?))
(define (compare-file-index-query database snapshot query [limit 8])
  (unless (exact-nonnegative-integer? limit)
    (raise-argument-error 'compare-file-index-query "exact-nonnegative-integer?" limit))
  (define q (string-trim query))
  (define start (current-inexact-monotonic-milliseconds))
  (define baseline (file-index-search/status database q 256))
  (define old (rank-file-hits q (file-index-query-hits baseline) limit))
  (define middle (current-inexact-monotonic-milliseconds))
  (define new
    (rank-file-hits q
                    (remove-duplicates
                     (map path-hit
                          (append (snapshot-search snapshot q #:limit 256)
                                  (for/list ([id (in-list
                                                  (snapshot-search-pinyin-ids
                                                   snapshot q #:limit 256))])
                                    (snapshot-ref snapshot id))))
                     string=? #:key (lambda (hit) (file-path-key (cdr hit))))
                    limit))
  (define end (current-inexact-monotonic-milliseconds))
  (define old-keys (keys old))
  (define new-keys (keys new))
  (index-comparison (file-index-query-status baseline) old new
                    (filter (lambda (k) (not (member k new-keys))) old-keys)
                    (filter (lambda (k) (not (member k old-keys))) new-keys)
                    (- middle start) (- end middle)))
