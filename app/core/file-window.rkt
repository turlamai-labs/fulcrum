#lang racket/base

;; A launcher reads a stable, append-only sequence. Seed it with the ranked
;; V3/platform answer, then drain the indexed ranges once in a read snapshot.
;; Keep compact hit pairs, not native controls or formatted wire rows.
(require db racket/list racket/string
         "engine.rkt" "file-query.rkt" "path-normalize.rkt")
(provide make-file-browser browse-files! close-file-browser!)

(define width 64)
(struct browser (lock current previous) #:mutable)
(struct snapshot (query token blocks count phase cancelled initial) #:mutable)
(define (make-file-browser) (browser (make-semaphore 1) #f #f))
(define (cancel! s) (when s (set-snapshot-cancelled! s #t)))
(define (close-file-browser! b)
  (call-with-semaphore (browser-lock b)
    (lambda ()
      (cancel! (browser-current b))
      (cancel! (browser-previous b))
      (set-browser-current! b #f)
      (set-browser-previous! b #f))))

(define (push! s hit)
  (define i (snapshot-count s))
  (define block (hash-ref! (snapshot-blocks s) (quotient i width)
                           (lambda () (make-vector width))))
  (vector-set! block (remainder i width) hit)
  ;; Publish the tail only after the slot is readable.
  (set-snapshot-count! s (add1 i)))

(define (hit-at s i)
  (vector-ref (hash-ref (snapshot-blocks s) (quotient i width)) (remainder i width)))

;; Long project paths often differ only in the middle. The runtime's
;; sampled string hash can put all of them in one bucket. Fold every
;; character into a fixnum and keep the complete normalized path as
;; the equality key, even when two prefixes produce the same bucket.
(define (snapshot-key path)
  (define key (file-path-key path))
  (cons (for/fold ([code 0]) ([ch (in-string key)])
          (bitwise-and #x3fffffff (+ (* code 31) (char->integer ch))))
        key))

(define (collect! s db text filter seen)
  (define q (string-foldcase text))
  (define upper (string-append q "\U0010FFFF"))
  (define c (sqlite3-connect #:database db #:mode 'read-only #:use-place 'os-thread))
  (define (scan sql . args)
    (unless (snapshot-cancelled s)
      (for ([(name path) (apply in-query c sql #:fetch 256 args)]
            [i (in-naturals)] #:break (snapshot-cancelled s))
        (when (or (not filter) ((file-filter-matches? filter) name path))
          (define key (snapshot-key path))
          (unless (hash-has-key? seen key)
            (hash-set! seen key #t)
            (push! s (cons name path))))
        (when (= 255 (modulo i 256)) (sleep 0)))))
  (dynamic-wind
    void
    (lambda ()
      (call-with-transaction
       c
       (lambda ()
         (cond
           [filter
            (define prefix (file-filter-prefix filter))
            (if (string=? prefix "")
                (scan "SELECT name,path FROM files ORDER BY path")
                (scan "SELECT name,path FROM files WHERE folded_name>=? AND folded_name<? ORDER BY folded_name,path"
                      prefix (string-append prefix "\U0010FFFF")))]
           [else
            (scan "SELECT name,path FROM files WHERE folded_name>=? AND folded_name<? ORDER BY folded_name,path" q upper)
            (scan "SELECT f.name,f.path FROM file_pinyin p JOIN files f ON p.path=f.path
                   WHERE p.term>=? AND p.term<? ORDER BY p.term,p.path" q upper)
            (when (>= (string-length q) 2)
              (scan "SELECT name,path FROM files WHERE instr(folded_name,?)>1 ORDER BY folded_name,path" q))]))))
    (lambda () (disconnect c))))

(define (begin-snapshot! b engine query)
  (define text (string-trim (substring query 5)))
  (define s (snapshot query (symbol->string (gensym 'files)) (make-hasheqv) 0 "busy" #f '()))
  ;; Reserve before searching so an older, slower reply cannot evict a newer one.
  (call-with-semaphore (browser-lock b)
    (lambda ()
      (cancel! (browser-previous b))
      (set-browser-previous! b (browser-current b))
      (set-browser-current! b s)))
  (define seed (parameterize ([current-file-window? #t]) (engine-search engine query)))
  (set-snapshot-initial! s seed)
  (define seen (make-hash))
  (for ([row (in-list seed)] #:when (equal? (car row) "file.open"))
    (define path (list-ref row 4))
    (define key (snapshot-key path))
    (unless (hash-has-key? seen key)
      (hash-set! seen key #t)
      (push! s (cons (cadr row) path))))
  (define db (engine-file-index-path engine))
  (define filter
    (with-handlers ([exn:fail:user? (lambda (_) 'invalid)])
      (and (advanced-query? text) (compile-file-query text))))
  (cond
    [(or (eq? filter 'invalid) (not db) (not (file-exists? db))
         (eq? (engine-pref engine 'files-in-launcher) #f)
         (snapshot-cancelled s))
     (set-snapshot-phase! s "done")]
    [else
     (define worker
       (thread
        (lambda ()
          (with-handlers ([exn:fail? (lambda (_) (set-snapshot-phase! s "error"))])
            (collect! s db text filter seen)
            (set-snapshot-phase! s "done")))))
     ;; Usually the first window is ready immediately. Slow scans can never
     ;; hold up the first ranked answer or block a later key press.
     (sync/timeout 0.008 worker)])
  s)

;; The header is separate from selectable rows. Positions are zero-based;
;; -1 requests the tail, including while more matches are being collected.
;; Each range is [start,end). Merge overlaps so that small result sets
;; travel once. The wire adds at most eight windows regardless of depth.
(define (batch-ranges total base)
  (define edge (* 2 width))
  (define middle (* 4 width))
  (define start (max 0 (min (- total middle) (- base width))))
  (reverse
   (for/fold ([acc '()]) ([r (list (cons 0 (min total edge))
                                   (cons start (min total (+ start middle)))
                                   (cons (max 0 (- total edge)) total))])
     (if (and (pair? acc) (<= (car r) (cdar acc)))
         (cons (cons (caar acc) (max (cdar acc) (cdr r))) (cdr acc))
         (cons r acc)))))

(define (browse-files! browser engine input token target #:batch? [batch? #f])
  (define started (current-inexact-monotonic-milliseconds))
  (define query (string-trim input))
  (unless (explicit-find? query) (raise-user-error 'file-window "Expected a find query"))
  (when (eq? (engine-pref engine 'files-in-launcher) #f)
    (close-file-browser! browser))
  (define s
    (or (for/first ([item (list (browser-current browser) (browser-previous browser))]
                    #:when (and item (equal? token (snapshot-token item))
                                (equal? query (snapshot-query item)))) item)
        (begin-snapshot! browser engine query)))
  (define phase (snapshot-phase s))
  (define total (snapshot-count s))
  (define base (max 0 (min (- total width) (- (if (< target 0) total target) 32))))
  (define ranges
    (if (and batch? (positive? total))
        (batch-ranges total base)
        (list (cons base (min total (+ base width))))))
  (define rows
    (if (zero? total)
        (snapshot-initial s)
        (for*/list ([span (in-list ranges)] [i (in-range (car span) (cdr span))])
          (define hit (hit-at s i))
          (define r (file-open-result hit))
          (define row (result->row r))
          (define decorated
            (if (and (zero? i) (pair? (snapshot-initial s))
                     (string-prefix? (list-ref (car (snapshot-initial s)) 6) "find:"))
                (list-set row 6 (list-ref (car (snapshot-initial s)) 6)) row))
          (define meta (row-meta engine (substring query 5) r))
          (if (string=? meta "") decorated (append decorated (list meta))))))
  (define micros (inexact->exact (round (* 1000 (- (current-inexact-monotonic-milliseconds) started)))))
  (define header
    (list "file.window" (snapshot-token s) (number->string base)
          (number->string total) phase (number->string micros)))
  (cons (if (and batch? (positive? total))
            (append header
                    (append-map (lambda (r) (list (number->string (car r))
                                                  (number->string (cdr r)))) ranges))
            header)
        rows))
