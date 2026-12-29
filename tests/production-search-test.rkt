#lang racket/base
(require rackunit db racket/file racket/list
         "../app/core/files.rkt" "../app/core/file-index.rkt" "../app/core/file-search-segments.rkt"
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
        (names "ain.")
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
    (define root (make-temporary-file "fc-volume-~a" 'directory (find-system-path 'home-dir)))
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
           (check-true
            (call-with-volume (path->string drive)
              (lambda (handle)
                (let/ec found
                  (volume-enumerate! handle (lambda (entry) (found (record? entry))) void)
                  #f))))
           ;; Compare file identities, including when the journal expands
           ;; a short component of a Windows path to its long spelling.
           (define discovered #f)
           (define observed? #f)
           (let wait ([remaining 30])
             (define after (read-cursor))
             (check-true (valid-checkpoint? after before))
             (call-with-volume (path->string drive)
               (lambda (handle)
                 (volume-changes! handle before after
                   (lambda (parts r)
                     (set! discovered (build-path (apply build-path drive parts) (record-name r))))
                   void #:include? (lambda (r)
                                     (and (equal? (record-name r) "真实-main.c")
                                          (begin (set! observed? #t) #t))))))
             (when (and (not observed?) (positive? remaining))
               (sleep 0.05)
               (wait (sub1 remaining))))
           (check-true observed? "expected a create record for the fixture")
           (check-not-false discovered "the journal parent must resolve")
           (check-equal? (file-or-directory-identity discovered) (file-or-directory-identity fixture))
           (displayln "Native NTFS MFT and journal replay verified")]
          [else (displayln "Volume access unavailable; native directory enumeration verified")]))
      (lambda () (delete-directory/files root)))))

(test-case "the cold segment answers before SQLite opens and retires even after a failed write"
  (define dir (make-temporary-file "fc-early-~a" 'directory))
  (define db (build-path dir "empty.db"))
  (define hits '(("prefix-main.c" . "C:\\a\\prefix-main.c")
                 ("main.c" . "D:\\src\\main.c")
                 ("报告.txt" . "C:\\docs\\报告.txt")))
  (dynamic-wind void
    (lambda ()
      (check-exn #rx"write refused"
        (lambda ()
          (with-first-segment db hits
            (lambda ()
              (check-equal? (file-index-search db "main.c" 1) (list (cadr hits)))
              (check-equal? (file-index-search db "baogao" 1) (list (caddr hits)))
              (check-false (file-exists? db)))
            (lambda () (error 'fixture "write refused")))))
      (check-false (first-segment-hits db "main.c" 1)))
    (lambda () (delete-directory/files dir))))

;; Force a missing system tool. Neither Spotlight nor locate can rescue
;; a broken reader, and the observer fires only on a live segment hit.
(for ([os '(macosx unix)])
  (test-case (format "~a find uses V3, preserves POSIX identity and survives restart" os)
    (define dir (make-temporary-file "fc-posix-~a" 'directory))
    (define db (build-path dir "catalog.sqlite"))
    (define root (build-path dir "root"))
    (make-directory root)
    (define eng #f)
    (define (local-search q limit #:os [os 'unix] #:index-path [db #f] #:catalog-ready? [ready? #f]
                          #:platform-stage? [platform? #t])
      (file-search/status q limit #:os os #:index-path db #:catalog-ready? ready?
                          #:platform-stage? platform? #:resolve (lambda (_) #f)))
    (define (start!)
      (set! eng (make-engine #:clipboard-store #f #:snippet-store #f #:plugin-manager #f
                             #:file-search-os os #:file-index-path db
                             #:file-platform-search local-search
                             #:file-catalog-roots (list root)))
      (engine-start-file-catalog! eng))
    (define (hits text)
      (for/list ([r (engine-search eng (string-append "find " text))]
                 #:when (equal? (car r) "file.open"))
        (cons (cadr r) (list-ref r 4))))
    (define (resident text)
      (define observed? #f)
      (parameterize ([current-segment-observer (lambda (_) (set! observed? #t))])
        (let loop ([left 150])
          (define rows (hits text))
          (cond [observed? rows]
                [(zero? left) (fail-check (format "no V3 candidate for ~a" text))]
                [else (sleep 0.05) (loop (sub1 left))]))))
    (define (token)
      (define c (sqlite3-connect #:database db #:mode 'read-only))
      (dynamic-wind void
        (lambda () (query-value c "SELECT token FROM search_segments WHERE substr(payload,1,8)=X'46554C4944583033'"))
        (lambda () (disconnect c))))
    (define win-looking '("left\\right.c" . "/src/left\\right.c"))
    (define chinese '("报告.txt" . "/docs/报告.txt"))
    (define both '(("main.c" . "/src/main.c") ("MAIN.C" . "/src/MAIN.C")))
    (dynamic-wind void
      (lambda ()
        (check-true (file-index-upsert-hits! db (list* win-looking chinese both)))
        (start!)
        (check-equal? (resident "eft\\ri") (list win-looking))
        (check-equal? (resident "baogao") (list chinese))
        (check-equal? (resident "bg") (list chinese))
        (check-equal? (sort (resident "AIN.") string<? #:key cdr)
                      (sort both string<? #:key cdr))
        (define first-token (token))
        (engine-stop! eng)
        (start!)
        (check-equal? (resident "eft\\ri") (list win-looking))
        (check-equal? (token) first-token)
        (check-true (file-index-rename! db (cdr win-looking) "/src/later\\name.c"))
        (check-equal? (hits "eft\\ri") '())
        (check-equal? (hits "ter\\na") '(("later\\name.c" . "/src/later\\name.c")))
        (check-true (file-index-remove-paths! db '("/src/later\\name.c")))
        (check-equal? (hits "ter\\na") '()))
      (lambda () (when eng (engine-stop! eng)) (delete-directory/files dir)))))
