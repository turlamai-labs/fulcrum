#lang racket/base
(require db rackunit racket/file racket/list racket/string
         "../app/core/engine.rkt" "../app/core/file-index.rkt"
         "../app/core/file-window.rkt")

(define dir (make-temporary-file "file-window-~a" 'directory))
(define db (build-path dir "catalog.sqlite"))
(define e (make-engine #:clipboard-store #f #:snippet-store #f #:plugin-manager #f
                       #:file-search-os 'windows #:file-index-path db #:max-results 5))
(define b (make-file-browser))
(define (read-window text token target)
  (define res (browse-files! b e (string-append "find " text) token target))
  (check-equal? (caar res) "file.window")
  (check-true (<= (length (cdr res)) 64))
  res)
(define (complete text)
  (let loop ([rows (read-window text "" 0)] [n 0])
    (case (string->symbol (list-ref (car rows) 4))
      [(done) rows]
      [(busy) (when (> n 500) (error 'snapshot "timed out"))
              (sleep 0.01)
              (loop (read-window text (cadar rows) 0) (add1 n))]
      [else (error 'snapshot "error scanning ~a" text)])))
(define (paths rows) (map (lambda (row) (list-ref row 4)) (cdr rows)))
(define (fixtures name n)
  (for/list ([i (in-range n)]) (cons name (format "/project/~a/~a" i name))))
(define (drain text first)
  (define total (string->number (list-ref (car first) 3)))
  (define (get i) (read-window text (cadar first) i))
  (define all
    (append* (for/list ([start (in-range 0 total 64)])
               (define page (get (+ start 32)))
               (define base (string->number (list-ref (car page) 2)))
               (drop (paths page) (- start base)))))
  (check-equal? (last (paths (get -1))) (last all))
  (check-equal? (paths (get 0)) (paths first))
  (check-equal? (length all) (length (remove-duplicates all)))
  (sort all string<?))
(dynamic-wind
 void
 (lambda ()
   (define copies (fixtures "main.c" 385))
   (define chinese (fixtures "雷达.txt" 321))
   (check-true (file-index-upsert-hits! db (append copies chinese (fixtures "maintain.c" 23))))
   (for ([text '("main.c" "ain.c" "main" "literal:ain.c" "glob:main*.c" "leida" "ld")])
     (define first (complete text))
     (define expected
       (cond [(member text '("leida" "ld")) chinese]
             [(equal? text "main.c") copies]
             [else (append copies (fixtures "maintain.c" 23))]))
     (check-equal? (drain text first) (sort (map cdr expected) string<?) text))
   ;; A waiting catalog writer must yield to the reader and lock owner.
   (define lock (sqlite3-connect #:database db #:mode 'read/write))
   (query-exec lock "BEGIN IMMEDIATE")
   (define started (current-inexact-monotonic-milliseconds))
   (define wrote? #f)
   (define writer
     (thread (lambda ()
               (set! wrote? (file-index-upsert-hits! db '(("probe" . "/project/probe")))))))
   (sleep 0.07)
   (define elapsed (- (current-inexact-monotonic-milliseconds) started))
   (define first (complete "main.c"))
   (query-exec lock "COMMIT")
   (disconnect lock)
   (thread-wait writer)
   (check-true wrote?)
   (check-true (< elapsed 900) "index contention stalled the scheduler")
   (file-index-remove-paths! db (list (cdar copies)))
   (file-index-upsert-hits! db (list (cons "main.c" "/000/main.c")))
   (check-equal? (drain "main.c" first) (sort (map cdr copies) string<?))
   (check-equal? (drain "main.c" (complete "main.c"))
                 (sort (cons "/000/main.c" (map cdr (cdr copies))) string<?))
   (define off (make-engine #:clipboard-store #f #:snippet-store #f #:plugin-manager #f
                            #:file-index-path db #:pref-thunk (lambda (_) #f)))
   (define active (complete "main.c"))
   (check-equal? (cdr (browse-files! b off "find main.c" (cadar active) 300)) '())
   (check-equal? (cdr (browse-files! b off "find main.c" "" 0)) '())
   (engine-stop! off))
 (lambda () (close-file-browser! b) (engine-stop! e) (delete-directory/files dir)))
