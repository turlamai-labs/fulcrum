#lang racket/base
;; Opt-in indexed file queries. No user-supplied pattern goes to a shell,
;; SQL expression or backtracking regexp VM.
(require db racket/list racket/string "path-normalize.rkt" (only-in "file-index.rkt" file-index-page))
(provide advanced-query? compile-file-query query-catalog
         (struct-out file-filter) (struct-out query-page))

(struct file-filter (matches? scope prefix) #:transparent)
(struct query-page (hits partial?) #:transparent)
(define (advanced-query? s)
  (regexp-match? #px"^(?:glob|re|literal|ext|in|name|path|type|exclude):" s))

(define (invalid text) (raise-user-error 'find text))
(define (words s)
  (define out (open-output-string))
  (define result '())
  (define inside? #f)
  (define (flush!)
    (define w (get-output-string out))
    (unless (string=? w "") (set! result (cons w result)))
    (set! out (open-output-string)))
  (for ([ch (in-string s)])
    (cond [(char=? ch #\") (set! inside? (not inside?))]
          [(and (not inside?) (char-whitespace? ch)) (flush!)]
          [else (write-char ch out)]))
  (when inside? (invalid "Close the double quote"))
  (flush!)
  (reverse result))

;; Match a sequence of literal/any-character atoms, optionally followed
;; by ?, + or *. Keep just two rows of the dynamic programming table.
(define (matcher mode pattern)
  (define p (string-foldcase pattern))
  (define glob? (equal? mode "glob"))
  (define start? (or glob? (string-prefix? p "^")))
  (define n (string-length p))
  (define end? glob?)
  (define atoms
    (let loop ([i (if (and start? (not glob?)) 1 0)] [acc '()])
      (cond
        [(= i n) (reverse acc)]
        [else
         (define c (string-ref p i))
         (cond
           [(and (not glob?) (char=? c #\$) (= (add1 i) n))
            (set! end? #t) (reverse acc)]
           [(char=? c #\\)
            (when (= (add1 i) n) (invalid "Incomplete escape"))
            (define escaped (string-ref p (add1 i)))
            (when (and (not glob?) (or (char-alphabetic? escaped) (char-numeric? escaped)))
              (invalid "Only punctuation escapes are supported"))
            (loop (+ 2 i) (cons (cons escaped 'one) acc))]
           [glob?
            (loop (add1 i) (cons (case c [(#\*) '(any . many)] [(#\?) '(any . one)]
                                       [else (cons c 'one)]) acc))]
           [(memv c '(#\* #\+ #\?))
            (unless (and (pair? acc) (eq? (cdar acc) 'one))
              (invalid "A quantifier must follow one character"))
            (loop (add1 i) (cons (cons (caar acc) (case c [(#\*) 'many] [(#\+) 'plus] [else 'maybe]))
                                 (cdr acc)))]
           [(memv c '(#\( #\) #\[ #\] #\{ #\} #\| #\^ #\$))
            (invalid "Supported regex syntax: ^ $ . * + ? and escaped punctuation")]
           [else (loop (add1 i) (cons (cons (if (char=? c #\.) 'any c) 'one) acc))])])))
  (lambda (s)
    (define len (string-length s))
    (define prev (make-bytes (add1 len) (if start? 0 1)))
    (bytes-set! prev 0 1)
    (define next (make-bytes (add1 len)))
    (for ([atom (in-list atoms)])
      (define optional? (memq (cdr atom) '(many maybe)))
      (define repeat? (memq (cdr atom) '(many plus)))
      (bytes-set! next 0 (if optional? (bytes-ref prev 0) 0))
      (for ([i (in-range len)])
        (define j (add1 i))
        (bytes-set! next j
          (if (or (and optional? (= (bytes-ref prev j) 1))
                  (and (or (eq? (car atom) 'any) (char=? (car atom) (string-ref s i)))
                       (or (= (bytes-ref prev i) 1)
                           (and repeat? (= (bytes-ref next i) 1)))))
              1 0)))
      (define tmp prev) (set! prev next) (set! next tmp))
    (if end? (= (bytes-ref prev len) 1)
        (for/or ([b (in-bytes prev)]) (= b 1)))))

(define (normalize s) (string-replace s "\\" "/"))
(define (compile-file-query raw)
  (when (> (string-length raw) 1024) (invalid "Query too long"))
  (define scope #f)
  (define excludes '())
  (define (directory raw)
    (define s (normalize raw))
    (unless (or (regexp-match? #px"^[A-Za-z]:/" s)
                (regexp-match? #px"^//[^/]+/[^/]+" s)
                (and (string-prefix? s "/") (not (string-prefix? s "//"))))
      (invalid "Use an absolute directory for in: or exclude:"))
    (when (member ".." (string-split s "/")) (invalid "Remove .. from the directory"))
    (if (string-suffix? s "/") s (string-append s "/")))
  (define suffix #f)
  (define path? #f)
  (define prefix "")
  (define match? #f)
  (for ([w (in-list (words raw))])
    (define m (regexp-match #px"^([a-z]+):(.+)$" w))
    (unless m (invalid "Use glob:*.c ext:c in:\"/project folder\" or re:^main"))
    (define value (caddr m))
    (define mode (cadr m))
    (cond
      [(equal? mode "in")
       (when scope (invalid "Use one scope"))
       (set! scope (directory value))]
      [(equal? mode "exclude")
       (set! excludes (cons (directory value) excludes))]
      [(equal? mode "ext")
       (when suffix (invalid "Use one extension"))
       (set! suffix (string-append "." (string-foldcase (string-trim value "."))))]
      [(equal? mode "type")
       (unless (equal? value "file") (invalid "The current index contains files only"))]
      [(member mode '("glob" "re" "literal" "name" "path"))
       (when match? (invalid "Use one filename or path expression"))
       (when (> (string-length value) 128) (invalid "Pattern exceeds 128 characters"))
       (set! path? (equal? mode "path"))
       (define needle (string-foldcase (if path? (normalize value) value)))
       ;; Narrow through the filename B-tree only when the leading text
       ;; is mandatory. Never turn an optional atom into a required prefix.
       (when (equal? mode "glob")
         (set! prefix (car (regexp-match #px"^[^*?\\\\]*" needle))))
       (when (and (equal? mode "re") (string-prefix? needle "^"))
         (define parts (regexp-match #px"^([[:alnum:]_-]+)(.*)$" (substring needle 1)))
         (when parts
           (define fixed (cadr parts))
           (set! prefix (if (regexp-match? #px"^[?*]" (caddr parts))
                            (substring fixed 0 (sub1 (string-length fixed))) fixed))))
       (set! match? (if (member mode '("glob" "re")) (matcher mode needle)
                        (lambda (s) (string-contains? s needle))))]
      [else (invalid "Unknown file filter")]))
  (unless (or match? scope suffix) (invalid "Add a pattern, extension or scope"))
  (define boundary (and scope (file-path-key (normalize-file-path scope))))
  (define omitted (map (lambda (dir) (file-path-key (normalize-file-path dir))) excludes))
  (file-filter
   (lambda (name path)
     (define key (and (or boundary (pair? omitted)) (file-path-key (normalize-file-path path))))
     (and (or (not boundary) (string-prefix? key boundary))
          (not (for/or ([dir (in-list omitted)]) (string-prefix? key dir)))
          (or (not suffix) (string-suffix? (string-foldcase name) suffix))
          (or (not match?)
              (and (< (string-length (if path? path name)) 4096)
                   (match? (string-foldcase (if path? (normalize path) name)))))))
   scope prefix))

(define (query-catalog path filter #:limit [limit 8] #:cancel [cancel never-evt] #:budget-ms [budget 80])
  (define deadline (+ (current-inexact-monotonic-milliseconds) budget))
  (define (stop?) (or (sync/timeout 0 cancel) (>= (current-inexact-monotonic-milliseconds) deadline)))
  (cond
    [(or (not path) (not (file-exists? path)) (stop?)) (query-page '() #t)]
    [else
     (define conn (sqlite3-connect #:database path #:mode 'read-only #:busy-retry-limit 0))
     (dynamic-wind
       void
       (lambda ()
         (define hits '())
         (define visited 0)
         (define prefix (file-filter-prefix filter))
         (define scope (file-filter-scope filter))
         (define seen (make-hash))
         (define (full?) (or (stop?) (>= visited 4096) (>= (length hits) limit)))
         (define (scan rows)
           (for ([(name filename) rows] #:break (full?))
             (set! visited (add1 visited))
             (when ((file-filter-matches? filter) name filename)
               (define key (file-path-key filename))
               (unless (hash-ref seen key #f)
                 (hash-set! seen key #t)
                 (set! hits (cons (cons name filename) hits))))))
         (define (scan-path start)
           (unless (full?)
             (scan (in-query conn "SELECT name,path FROM files WHERE path>=? AND path<? ORDER BY path LIMIT ?"
                             start (string-append start "\U0010FFFF") (- 4096 visited) #:fetch 64))))
         ;; Walk the requested subtree before unrelated paths can exhaust
         ;; the budget. The catalog stores Windows paths with backslashes.
         ;; Preserve the case-insensitive fallback for Windows spellings.
         (when scope
           (define native (normalize-file-path scope))
           (scan-path native)
           (when (regexp-match? #px"^[a-z]:" native)
             (scan-path (string-append (string-upcase (substring native 0 1)) (substring native 1)))))
         (when (and (not (full?)) (or (not scope) (windows-path-form? scope)))
           (cond
             [(not (string=? prefix ""))
              (scan (in-query conn "SELECT name,path FROM files WHERE folded_name>=? AND folded_name<? ORDER BY folded_name,path LIMIT ?"
                              prefix (string-append prefix "\U0010FFFF") (- 4096 visited) #:fetch 64))]
             [(and scope (regexp-match? #px"^[A-Za-z]:" scope))
              (define drive (substring scope 0 2))
              (scan-path (string-upcase drive))
              (scan-path (string-downcase drive))]
             [scope (scan-path "\\\\")]
             [else (scan (in-query conn "SELECT name,path FROM files ORDER BY path LIMIT 4096" #:fetch 64))]))
         ;; A scoped search cannot gain matches from a different drive.
         (define page
           (if scope
               (reverse hits)
               (file-index-page conn (reverse hits) limit
                                #:stop? (lambda () (or (stop?) (>= visited 4096)))
                                #:accept? (lambda (hit)
                                            (set! visited (add1 visited))
                                            ((file-filter-matches? filter) (car hit) (cdr hit))))))
         (query-page page (or (= visited 4096) (>= (length hits) limit) (and (stop?) #t))))
       (lambda () (disconnect conn)))]))
