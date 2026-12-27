#lang racket/base
;; Read-only local volume access. Never enable privileges or create a journal.
(require ffi/unsafe ffi/winapi racket/string "fs-watch-parse.rkt")
(provide fixed-drives fast-directory call-with-volume volume-checkpoint
         volume-enumerate! volume-changes! readable-directory? parse-usn! valid-checkpoint?
         (struct-out checkpoint) (struct-out record))

(define kernel (and (eq? (system-type 'os) 'windows) (ffi-lib "kernel32")))
(define-syntax-rule (api name signature)
  (and kernel (get-ffi-obj name kernel signature (lambda () #f))))
(define drives (api "GetLogicalDrives" (_fun #:abi winapi -> _uint32)))
(define drive-type (api "GetDriveTypeW" (_fun #:abi winapi _string/utf-16 -> _uint32)))
(define (fixed-drives)
  (and drives drive-type
       (let ([mask (drives)])
         (and (positive? mask)
              (for/list ([i (in-range 26)] #:when (bitwise-bit-set? mask i)
                         #:do [(define root (string (integer->char (+ 65 i)) #\: #\\))]
                         #:when (= (drive-type root) 3))
                (string->path root))))))

;; One directory entry supplies both name and attributes. No per-child
;; directory-exists?/file-exists?/link-exists? calls on the fallback walk.
(define first-file
  (api "FindFirstFileExW" (_fun #:abi winapi #:save-errno 'windows
                                _string/utf-16 _int _bytes _int _pointer _uint32 -> _intptr)))
(define next-file
  (api "FindNextFileW" (_fun #:abi winapi #:save-errno 'windows _intptr _bytes -> _int)))
(define close-find (api "FindClose" (_fun #:abi winapi _intptr -> _int)))
(define (fast-directory directory #:limit [limit #f])
  (and first-file next-file close-find
       (let* ([buffer (make-bytes 592)]
              [handle (first-file (path->string (build-path directory "*")) 1 buffer 0 #f 2)])
         (if (= handle -1)
             (and (= (saved-errno) 2) '())
             (dynamic-wind void
               (lambda ()
                 (let loop ([out '()] [remaining limit])
                   (define attrs (le32 buffer 0))
                   (define end (for/first ([i (in-range 44 564 2)]
                                           #:when (and (zero? (bytes-ref buffer i))
                                                       (zero? (bytes-ref buffer (add1 i))))) i))
                   (define name (utf16le-region->string buffer 44 end))
                   (define items
                     (if (or (member name '("." "..")) (bitwise-bit-set? attrs 10))
                         out
                         (cons (cons (bitwise-bit-set? attrs 4) (build-path directory name)) out)))
                   (cond
                     [(and remaining (= remaining 1)) (reverse items)]
                     [(zero? (next-file handle buffer)) (and (= (saved-errno) 18) (reverse items))]
                     [else (loop items (and remaining (sub1 remaining)))])))
               (lambda () (close-find handle)))))))

(define open-volume
  (api "CreateFileW" (_fun #:abi winapi _string/utf-16 _uint32 _uint32 _pointer
                            _uint32 _uint32 _pointer -> _intptr)))
(define close-handle (api "CloseHandle" (_fun #:abi winapi _intptr -> _int)))
(define control
  (api "DeviceIoControl" (_fun #:abi winapi #:save-errno 'windows
                               _intptr _uint32 _bytes _uint32 _bytes _uint32 _bytes _pointer -> _int)))
(define (call-with-volume root proc)
  (and open-volume control close-handle
       (regexp-match? #rx"^[A-Za-z]:\\\\$" root)
       (= (drive-type root) 3)
       (let ([name (string-append "\\\\.\\" (substring root 0 2))]
             [h -1])
         ;; A catalog cursor yields via a continuation. Close on every
         ;; suspension, reacquire on resume and never retain a stale handle.
         (dynamic-wind
           (lambda ()
             (set! h (open-volume name #x80000000 7 #f 3 0 #f))
             (when (= -1 h) (error 'volume "no volume access")))
           (lambda () (proc (lambda () h)))
           (lambda () (close-handle h))))))

(define (readable-directory? path)
  (define h (open-volume path 1 7 #f 3 #x02000000 #f))
  (and (not (= -1 h)) (begin (close-handle h) #t)))

(define (request handle code input [size 131072])
  (define output (make-bytes size))
  (define returned (make-bytes 4))
  (cond
    [(positive? (control handle code input (bytes-length input) output size returned #f))
     (subbytes output 0 (le32 returned 0))]
    [(and (= code #x900b3) (= (saved-errno) 38)) eof]
    [else (error 'volume "control failed or unavailable")]))

(struct checkpoint (id first next) #:transparent)
(define (le64 b i) (integer-bytes->integer b #f #f i (+ i 8)))
(define (u64 n) (integer->integer-bytes n 8 #f #f))
(define (volume-checkpoint handle)
  (define b (request handle #x900f4 #"" 128))
  (checkpoint (le64 b 0) (le64 b 8) (le64 b 16)))
(define (valid-checkpoint? now old)
  (and old (= (checkpoint-id now) (checkpoint-id old))
       (<= (checkpoint-first now) (checkpoint-next old) (checkpoint-next now))))

;; Only accept the documented V2 layout. Unknown versions, malformed offsets
;; and stalled continuations invalidate the pass, never an empty inventory.
(struct record (id parent name directory? reparse?) #:transparent)
(define (parse-usn! bytes emit!)
  (define size (bytes-length bytes))
  (define (u16 offset) (integer-bytes->integer bytes #f #f offset (+ 2 offset)))
  (define next (le64 bytes 0))
  (let loop ([start 8])
    (unless (= start size)
      (define length (le32 bytes start))
      (unless (and (>= length 60) (<= (+ start length) size) (= 2 (u16 (+ start 4))))
        (error 'journal "bad record framing"))
      (define count (u16 (+ start 56)))
      (define offset (u16 (+ start 58)))
      (unless (and (positive? count) (even? count) (even? offset) (>= offset 60)
                   (<= (+ offset count) length))
        (error 'journal "bad name span"))
      (define attrs (le32 bytes (+ start 52)))
      (define name (utf16le-region->string bytes (+ start offset) (+ start offset count)))
      (when (or (string-contains? name "\\") (string-contains? name "/")
                (string-contains? name ":") (string-contains? name (string #\nul)) (equal? name ".."))
        (error 'journal "not a leaf name"))
      (emit! (record (le64 bytes (+ start 8)) (le64 bytes (+ start 16)) name
                     (bitwise-bit-set? attrs 4) (bitwise-bit-set? attrs 10)))
      (loop (+ start length))))
  next)

(define (mft-block h start)
  (request h #x900b3 (bytes-append (u64 start) (u64 0) (u64 #x7fffffffffffffff))))
(define (volume-enumerate! h emit! yield!)
  (let loop ([cursor 0])
    (define block (mft-block (h) cursor))
    (unless (eof-object? block)
      (define next (parse-usn! block emit!))
      (unless (> next cursor) (error 'mft "stalled enumeration"))
      (yield!)
      (loop next))))

;; Resolve only changed parent chains on restart. StartFileReferenceNumber
;; is the MFT slot; check the full sequence number against recycled records.
(define (lookup-parent h id)
  (define block (mft-block h (bitwise-and #xffffffffffff id)))
  (when (eof-object? block) (error 'journal "missing parent"))
  (let/ec found
    (parse-usn! block (lambda (r)
                        (unless (and (= id (record-id r)) (record-directory? r))
                          (error 'journal "recycled parent"))
                        (found r)))
    (error 'journal "missing parent")))

(define (volume-changes! h old now visit! yield! #:include? [include? (lambda (_) #t)])
  (unless (valid-checkpoint? now old) (error 'journal "expired checkpoint"))
  (define parents (make-hash))
  (define (resolve id [depth 0])
    (when (> depth 256) (error 'journal "invalid parent chain"))
    (hash-ref! parents id
      (lambda ()
        (cond
          [(= (bitwise-and id #xffffffffffff) 5) '()]
          [else
           (define r (lookup-parent (h) id))
           (and (not (record-reparse? r))
                (let ([ancestor (resolve (record-parent r) (add1 depth))])
                  (and ancestor (append ancestor (list (record-name r))))))]))))
  (let loop ([cursor (checkpoint-next old)] [round 0])
    (when (< cursor (checkpoint-next now))
      (when (> round 128) (error 'journal "large gap"))
      ;; FILE_CREATE, FILE_DELETE, RENAME_OLD/NEW_NAME and HARD_LINK_CHANGE.
      (define block
        (request (h) #x900bb (bytes-append (u64 cursor) (u64 #x13300)
                                          (u64 0) (u64 0) (u64 (checkpoint-id now)))))
      (define next
        (parse-usn! block
          (lambda (r)
            (define parts (and (include? r) (resolve (record-parent r))))
            (when parts (visit! parts r)))))
      (unless (> next cursor) (error 'journal "stalled replay"))
      (yield!)
      (loop next (add1 round)))))
