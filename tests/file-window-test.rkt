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
   ;; Compare every cached range with the normal cursor, including a
   ;; disjoint middle window, overlapping tails and small result sets.
   (define large (fixtures "large.c" 1025))
   (check-true (file-index-upsert-hits! db large))
   (for ([text '("large.c" "main.c" "maintain.c" "probe")])
     (define seed (complete text))
     (define token (cadar seed))
     (define total (string->number (list-ref (car seed) 3)))
     (for ([pos '(0 64 257 512 992 -1)])
       (define batch (browse-files! b e (string-append "find " text) token pos #:batch? #t))
       (define pairs (map string->number (drop (car batch) 6)))
       (define ids
         (let loop ([bounds pairs])
           (if (null? bounds) '()
               (append (range (car bounds) (cadr bounds)) (loop (cddr bounds))))))
       (check-true (<= (length ids) 512))
       (check-equal? (length ids) (length (cdr batch)))
       (check-equal? ids (sort (remove-duplicates ids) <))
       (check-equal? (car ids) 0)
       (check-equal? (last ids) (sub1 total))
       (define index (for/hash ([id ids] [row (cdr batch)]) (values id row)))
       (for ([target (list 0 pos -1)])
         (define standard (read-window text token target))
         (define offset (string->number (list-ref (car standard) 2)))
         (check-equal? (for/list ([i (in-range offset (+ offset (length (cdr standard))))])
                         (hash-ref index i))
                       (cdr standard)))))
   ;; Equal-length project roots share the same sampled prefix and suffix.
   ;; Aa and BB also collide in the full polynomial fold. Both paths must
   ;; survive, while two spellings of a Windows path remain one hit.
   (define root (string-append "/" (make-string 160 #\a) "/"))
   (define suffix (string-append "/" (make-string 90 #\z) "/shared.c"))
   (define deep (for/list ([name (in-list (cons "Aa" (cons "BB" (map number->string (range 1000 3000)))))])
                  (cons "shared.c" (string-append root name suffix))))
   (check-true (file-index-upsert-hits!
                db (append deep (list (cons "shared.c" "D:/SRC/shared.c")
                                      (cons "shared.c" "d:/src/shared.c")))))
   (define snapshot (complete "shared.c"))
   (check-equal? (list-ref (car snapshot) 3) (number->string (add1 (length deep))))
   (define found
     (for*/list ([target (in-range 32 (+ (length deep) 32) 64)]
                 [path (in-list (paths (read-window "shared.c" (cadar snapshot) target)))]
                 #:when (string-prefix? path root)) path))
   (check-equal? (for/fold ([out null]) ([path (in-list (sort found string>?))])
                   (if (and (pair? out) (string=? (car out) path)) out (cons path out)))
                 (sort (map cdr deep) string<?))
   (define off (make-engine #:clipboard-store #f #:snippet-store #f #:plugin-manager #f
                            #:file-index-path db #:pref-thunk (lambda (_) #f)))
   (define active (complete "main.c"))
   (check-equal? (cdr (browse-files! b off "find main.c" (cadar active) 300)) '())
   (check-equal? (cdr (browse-files! b off "find main.c" "" 0)) '())
   (engine-stop! off))
 (lambda () (close-file-browser! b) (engine-stop! e) (delete-directory/files dir)))
