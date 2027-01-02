#lang racket/base
;; SQLite owns paths and atomic publication. Each immutable segment has a
;; unique token even across catalog replacement. Readers only use segments
;; whose token is visible in their own read transaction.
(require db racket/sequence racket/list racket/string
         "file-segment.rkt" "file-segment-storage.rkt")
(provide with-first-segment first-segment-hits start-segments! stop-segments! segment-lookup current-segment-observer)

(struct runtime (stop loaded thread windows?) #:mutable)
(define runtimes (make-hash))
(define current-segment-observer (make-parameter void))
(define capacity 16384)

;; Windows uses this preview only when seeding a brand-new database.
;; Publish before the first write. Drop the snapshot even on write failure,
;; and let the live catalog supply every subsequent query.
(define bootstraps (make-hash))
(define (with-first-segment path hits ready! commit!)
  (define seg (build-file-segment (map cdr hits) #:windows? #t))
  (define entry (cons seg (list->vector hits)))
  (dynamic-wind
    (lambda () (hash-set! bootstraps path entry))
    (lambda () (ready!) (commit!))
    (lambda ()
      (when (eq? entry (hash-ref bootstraps path #f))
        (hash-remove! bootstraps path)))))

(define (first-segment-hits path q limit)
  (define entry (hash-ref bootstraps path #f))
  (and entry
       (let* ([seg (car entry)] [hits (cdr entry)] [n (vector-length hits)]
              [ids (remove-duplicates
                    (append (file-segment-search-ids seg q #:limit n)
                            (file-segment-search-pinyin-ids seg q #:limit n)))])
         (define-values (exact other)
           (partition (lambda (id) (string-ci=? q (car (vector-ref hits id)))) ids))
         (for/list ([i (append exact other)] [_ (in-range limit)])
           (vector-ref hits i)))))

(define (install! c)
  (unless (member "segment" (query-list c "SELECT name FROM pragma_table_info('files')"))
    (query-exec c "ALTER TABLE files ADD COLUMN segment INTEGER NOT NULL DEFAULT 0"))
  (query-exec c "CREATE TABLE IF NOT EXISTS search_segments (
    id INTEGER PRIMARY KEY, token TEXT UNIQUE, payload BLOB NOT NULL,
    size INTEGER NOT NULL, dead INTEGER NOT NULL DEFAULT 0)")
  (query-exec c "CREATE INDEX IF NOT EXISTS files_pending ON files(path) WHERE segment=0")
  (query-exec c "CREATE TRIGGER IF NOT EXISTS segment_delete AFTER DELETE ON files
    WHEN OLD.segment<>0 BEGIN
    UPDATE search_segments SET dead=dead+1 WHERE id=OLD.segment; END")
  (query-exec c "CREATE TRIGGER IF NOT EXISTS segment_move AFTER UPDATE OF path,name ON files
    WHEN OLD.segment<>0 AND (OLD.path<>NEW.path OR OLD.name<>NEW.name) BEGIN
    UPDATE search_segments SET dead=dead+1 WHERE id=OLD.segment;
    UPDATE files SET segment=0 WHERE path=NEW.path; END"))

(define (retire! c id token)
  (call-with-transaction c
    (lambda ()
      (when (query-maybe-value c "SELECT 1 FROM search_segments WHERE id=? AND token=?" id token)
        (query-exec c "UPDATE files SET segment=0 WHERE segment=?" id)
        (query-exec c "DELETE FROM search_segments WHERE id=?" id)))
    #:option 'immediate))

(define (stopped? rt) (sync/timeout 0 (semaphore-peek-evt (runtime-stop rt))))
(define (maintain! c rt flush?)
  (define cache (runtime-loaded rt))
  (define entries (query-rows c "SELECT id,token,size,dead FROM search_segments"))
  (define live (for/hash ([e entries]) (values (vector-ref e 1) #t)))
  (for ([token (in-hash-keys cache)] #:unless (hash-ref live token #f))
    (hash-remove! cache token))
  (for ([entry entries] #:break (stopped? rt))
    (define id (vector-ref entry 0))
    (define token (vector-ref entry 1))
    (define n (vector-ref entry 2))
    (cond
      [(>= (* 4 (vector-ref entry 3)) n) (retire! c id token)]
      [(not (hash-has-key? cache token))
       (define blob (query-maybe-value c "SELECT payload FROM search_segments WHERE token=?" token))
       (when blob
         (define seg (with-handlers ([exn:fail? (lambda (_) #f)]) (bytes->file-segment blob)))
         (if (and seg (= (file-segment-count seg) n))
             (hash-set! cache token seg)
             (retire! c id token)))
       (sleep 0)]))
  ;; Keep small changes in the indexed delta. Publishing a tiny segment for
  ;; every watcher batch would make warm lookups slower as the app stays open.
  (define threshold (cond [(not (query-maybe-value c "SELECT 1 FROM search_segments LIMIT 1")) 1] [flush? 1024] [else capacity]))
  (define paths
    (if (and (not (stopped? rt))
             (query-maybe-value c "SELECT 1 FROM files INDEXED BY files_pending
                                   WHERE segment=0 LIMIT 1 OFFSET ?" (sub1 threshold)))
        (query-list c "SELECT path FROM files INDEXED BY files_pending
                       WHERE segment=0 ORDER BY path LIMIT ?" capacity)
        '()))
  (define n (length paths))
  (and (positive? n) (not (stopped? rt))
       (let* ([seg (build-file-segment paths #:windows? (runtime-windows? rt))]
              [blob (file-segment->bytes seg)]
              [token (query-value c "SELECT hex(randomblob(16))")])
         ;; Build outside the write lock. Claim exactly the original paths;
         ;; a delete during construction is counted as a tombstone.
         (unless (stopped? rt)
           (call-with-transaction c
             (lambda ()
               (query-exec c "INSERT INTO search_segments(token,payload,size) VALUES(?,?,?)" token blob n)
               (define id (query-value c "SELECT last_insert_rowid()"))
               (define claimed
                 (for/sum ([chunk (in-slice 400 paths)])
                   (define qs (string-join (make-list (length chunk) "?") ","))
                   (apply query-exec c (string-append "UPDATE files SET segment=? WHERE segment=0 AND path IN (" qs ")") id chunk)
                   (query-value c "SELECT changes()")))
               (query-exec c "UPDATE search_segments SET dead=? WHERE id=?" (- n claimed) id))
             #:option 'immediate)
           (hash-set! cache token seg))
         #t)))

(define (start-segments! path connect ready-evt #:windows? windows?)
  (define rt (runtime (make-semaphore 0) (make-hash) #f windows?))
  (hash-set! runtimes path rt)
  (set-runtime-thread! rt
    (thread
     (lambda ()
       ;; Avoid racing schema initialization and the very first catalog
       ;; write. The foreground reader already has a searchable first page.
       (sync ready-evt (semaphore-peek-evt (runtime-stop rt)))
       (unless (stopped? rt)
        (let retry ()
         (with-handlers ([exn:fail? (lambda (e)
                                      (when (getenv "FULCRUM_INDEX_DEBUG")
                                        (eprintf "Segment maintenance: ~a\n" (exn-message e))))])
           (define c (connect))
           (dynamic-wind void
             (lambda ()
               (install! c)
               (let loop ([ticks 0])
                 (unless (stopped? rt)
                   (define built? (maintain! c rt (zero? (modulo ticks 10))))
                   (unless (sync/timeout (if built? 0.02 1) (semaphore-peek-evt (runtime-stop rt)))
                     (loop (add1 ticks))))))
             (lambda () (disconnect c))))
         (unless (sync/timeout 2 (semaphore-peek-evt (runtime-stop rt))) (retry)))))))
  rt)

(define (stop-segments! path rt)
  (when (eq? (hash-ref runtimes path #f) rt) (hash-remove! runtimes path))
  (semaphore-post (runtime-stop rt))
  (sync/timeout 3 (thread-dead-evt (runtime-thread rt)))
  (void))

;; Return #f until all published segments are resident. The caller uses
;; the original SQLite lookup on an unavailable or damaged generation.
(define (segment-lookup path c q limit)
  (define rt (hash-ref runtimes path #f))
  (and rt (positive? (hash-count (runtime-loaded rt)))
       (with-handlers ([exn:fail? (lambda (_) #f)])
         (let/ec fallback
           (define entries (query-rows c "SELECT id,token,dead FROM search_segments ORDER BY id"))
           (when (null? entries) (fallback #f))
           (define (collect pinyin?)
             (define search (if pinyin? file-segment-search-pinyin-ids file-segment-search-ids))
             (define hits '())
             (for ([e entries] #:break (>= (length hits) limit))
               (define seg (hash-ref (runtime-loaded rt) (vector-ref e 1) (lambda () (fallback #f))))
               (define dead (vector-ref e 2))
               (define paths
                 (for/list ([i (in-list (search seg q #:limit (+ limit dead)))])
                   (file-segment-ref seg i)))
               ;; Validate the path in the same MVCC snapshot. Overfetch by
               ;; the dead count so deleted paths cannot hide later hits.
               (for ([chunk (in-slice 400 paths)] #:break (>= (length hits) limit))
                 (define qs (string-join (make-list (length chunk) "?") ","))
                 (set! hits (append hits (apply query-rows c
                    (string-append "SELECT name,path FROM files WHERE segment=? AND path IN (" qs ") ORDER BY folded_name,path")
                    (vector-ref e 0) chunk)))))
             (take hits (min (length hits) limit)))
           (define literal (if (> (string-length q) 1) (collect #f) '()))
           (define pinyin (collect #t))
           (when (or (pair? literal) (pair? pinyin))
             ((current-segment-observer) (length entries)))
           (cons literal pinyin)))))
