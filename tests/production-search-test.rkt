#lang racket/base
(require rackunit db racket/file racket/list
         "../app/core/file-index.rkt" "../app/core/file-search-segments.rkt"
         "../app/core/engine.rkt" "../app/core/windows-volume.rkt"
         "../app/core/ntfs-catalog.rkt" "../app/core/fs-watch-parse.rkt")

(test-case "real Windows find selects durable postings, merges new rows and ignores tombstones"
  (define dir (make-temporary-file "fc-seg-~a" 'directory))
  (define db (build-path dir "catalog.sqlite"))
  (define root (build-path dir "root"))
  (make-directory root)
  (define eng #f)
  (define (start)
    (set! eng (make-engine #:clipboard-store #f #:snippet-store #f #:plugin-manager #f
                           #:file-search-os 'windows #:file-index-path db
                           #:file-catalog-roots (list root)))
    (engine-start-file-catalog! eng))
  (define (names q)
    (for/list ([row (engine-search eng (string-append "find " q))]
               #:when (equal? "file.open" (car row)))
      (cadr row)))
  (define (loaded!)
    (define used? #f)
    (parameterize ([current-segment-observer (lambda (_) (set! used? #t))])
      (let loop ([left 150])
        (names "iddle")
        (unless (or used? (zero? left)) (sleep 0.05) (loop (sub1 left)))))
    (check-true used?))
  (dynamic-wind void
    (lambda ()
      (check-true (file-index-upsert-hits! db '(("middle.c" . "C:\\src\\middle.c")
                                                ("报告.txt" . "D:\\docs\\报告.txt")
                                                ("main.c" . "C:\\src\\main.c")
                                                ("old.c" . "D:\\src\\old.c")
                                                ("other.c" . "C:\\other.c"))))
      (start)
      (loaded!)
      (check-not-false (member "middle.c" (names "iddl")))
      (check-not-false (member "报告.txt" (names "baogao")))
      (check-true (file-index-rename! db "C:\\src\\middle.c" "C:\\src\\new-middle.c"))
      (check-equal? (names "iddl") '("new-middle.c"))
      (check-true (file-index-remove-paths! db '("C:\\src\\new-middle.c")))
      (check-equal? (names "iddl") '())
      (engine-stop! eng)
      (start)
      (loaded!)
      (check-not-false (member "main.c" (names "ain.")))
      (engine-stop! eng)
      (define c (sqlite3-connect #:database db))
      (query-exec c "UPDATE search_segments SET payload=X'00'")
      (disconnect c)
      (start)
      (check-not-false (member "main.c" (names "ain.")))
      (loaded!)
      (check-not-false (member "main.c" (names "ain."))))
    (lambda () (when eng (engine-stop! eng)) (delete-directory/files dir))))

(test-case "journal V2 bounds, Unicode and discontinuities"
  (define b (make-bytes 80))
  (define (put i n len) (integer->integer-bytes n len #f #f b i))
  (put 0 20 8) (put 8 72 4) (put 12 2 2) (put 16 10 8) (put 24 5 8)
  (put 64 10 2) (put 66 60 2)
  (bytes-copy! b 68 (string->utf16le-bytes "新😀.c"))
  (check-equal? (parse-usn! b (lambda (r) (check-equal? r (record 10 5 "新😀.c" #f #f)))) 20)
  (put 64 100 2)
  (check-exn exn:fail? (lambda () (parse-usn! b void)))
  (put 12 3 2)
  (check-exn exn:fail? (lambda () (parse-usn! b void)))
  (check-true (valid-checkpoint? (checkpoint 1 10 100) (checkpoint 1 0 10)))
  (check-false (valid-checkpoint? (checkpoint 1 10 100) (checkpoint 2 0 10)))
  (check-false (valid-checkpoint? (checkpoint 1 10 100) (checkpoint 1 0 9))))

(test-case "MFT resolves out-of-order parents and skips reparse points and excluded trees"
  (define entries (list (record 42 10 "main.c" #f #f) (record 45 12 "other.c" #f #f)
                        (record 10 5 "src" #t #f) (record 12 5 ".git" #t #f)
                        (record 13 5 "link" #t #t) (record 14 13 "skip.c" #f #f)))
  (define hits '())
  (define (run access?)
    (mft-inventory! (current-directory) (lambda (emit) (for-each emit entries))
                    (lambda (p) (equal? (build-path (current-directory) ".git") p))
                    access? (lambda (p) (set! hits (cons p hits)))))
  (run (lambda (_) #t))
  (check-equal? hits (list (build-path (current-directory) "src" "main.c")))
  (check-exn exn:fail? (lambda () (run (lambda (_) #f)))))

(when (eq? (system-type 'os) 'windows)
  (test-case "Win32 directory enumeration and native NTFS changes when readable"
    (define root (make-temporary-file "fc-volume-~a" 'directory))
    (define fixture (build-path root "真实-main.c"))
    (define drive (car (explode-path root)))
    (define (read-cursor)
      (call-with-volume (path->string drive) (lambda (h) (volume-checkpoint (h)))))
    (dynamic-wind void
      (lambda ()
        (check-not-false (member drive (fixed-drives)))
        ;; A standard token can be denied volume access. Exercise the same
        ;; no-elevation directory path on every runner, privileged or not.
        (define before (with-handlers ([exn:fail? (lambda (_) #f)]) (read-cursor)))
        (display-to-file "int main() {}" fixture)
        (check-not-false (member (cons #f fixture) (fast-directory root)))
        (cond
          [before
           (define after (read-cursor))
           (check-true (valid-checkpoint? after before))
           (check-true
            (call-with-volume (path->string drive)
              (lambda (handle)
                (let/ec found
                  (volume-enumerate! handle (lambda (entry) (found (record? entry))) void)
                  #f))))
           (define found? #f)
           (call-with-volume (path->string drive)
             (lambda (handle)
               (volume-changes! handle before after
                 (lambda (parts r)
                   (when (equal? (record-name r) "真实-main.c")
                     (set! found? (string-ci=? (path->string (apply build-path drive parts))
                                               (path->string root)))))
                 void #:include? (lambda (r) (equal? (record-name r) "真实-main.c")))))
           (check-true found?)
           (displayln "Native NTFS MFT and journal replay verified")]
          [else (displayln "Volume access unavailable; native directory enumeration verified")]))
      (lambda () (delete-directory/files root)))))
