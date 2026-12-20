#lang racket/base

;; One nonblocking inotify descriptor per catalog. Register each directory
;; before its first listing, so changes during startup queue behind the scan.
(require ffi/unsafe
         ffi/unsafe/port
         racket/path
         "file-catalog.rkt")

(provide make-linux-monitor monitor-add! monitor-run! monitor-close!)

(define libc (ffi-lib #f))
(define (lookup name type) (get-ffi-obj name libc type (lambda () #f)))
(define init (lookup "inotify_init1" (_fun _int -> _int)))
(define add (lookup "inotify_add_watch" (_fun _int _path _uint32 -> _int)))
(define remove-watch (lookup "inotify_rm_watch" (_fun _int _int -> _int)))
(define read-fd (lookup "read" (_fun _int _bytes _size -> _intptr)))
(define close-fd (lookup "close" (_fun _int -> _int)))
(struct monitor (fd paths ids limited?) #:mutable)

(define (make-linux-monitor)
  (and (eq? (system-type 'os) 'unix)
       init add remove-watch read-fd close-fd
       (let ([fd (init #x80800)]) ; IN_NONBLOCK | IN_CLOEXEC
         (and (>= fd 0) (monitor fd (make-hash) (make-hash) #f)))))

(define (monitor-close! m)
  (when (and m (monitor-fd m))
    (define fd (monitor-fd m))
    (set-monitor-fd! m #f)
    (unsafe-fd->evt fd 'remove #f)
    (close-fd fd)
    (hash-clear! (monitor-paths m))
    (hash-clear! (monitor-ids m))))

(define (monitor-add! m dir)
  (and m (monitor-fd m)
       (not (hash-has-key? (monitor-ids m) dir))
       (not (link-exists? dir))
       ;; ONLYDIR, DONT_FOLLOW, MOVE_SELF, DELETE_SELF, DELETE, CREATE,
       ;; MOVED_TO and MOVED_FROM. Content writes do not affect filenames.
       (let ([id (add (monitor-fd m) dir #x03000fc0)])
         (cond
           [(negative? id) (set-monitor-limited?! m #t) #f]
           [else
            (define old (hash-ref (monitor-paths m) id #f))
            (when old (hash-remove! (monitor-ids m) old))
            (hash-set! (monitor-paths m) id dir)
            (hash-set! (monitor-ids m) dir id)
            #t]))))

(define (forget-tree! m dir)
  (for ([p (in-list (hash-keys (monitor-ids m)))]
        #:when (catalog-root-contains? (path->string dir) (path->string p)))
    (define id (hash-ref (monitor-ids m) p))
    (hash-remove! (monitor-ids m) p)
    (hash-remove! (monitor-paths m) id)
    (remove-watch (monitor-fd m) id)))

(define (collect! m buf count dirty)
  (define (word offset)
    (integer-bytes->integer buf #f (system-big-endian?) offset (+ offset 4)))
  (let loop ([i 0])
    (when (<= (+ i 16) count)
      (define dir (hash-ref (monitor-paths m) (word i) #f))
      (define mask (word (+ i 4)))
      (cond
        [(not (zero? (bitwise-and mask #x4000))) ; IN_Q_OVERFLOW
         (for ([path (in-hash-keys (monitor-ids m))]) (hash-set! dirty path #t))]
        [(and dir (not (zero? (bitwise-and mask #xac00)))) ; self moved/deleted/unmounted
         (forget-tree! m dir)]
        [dir (hash-set! dirty dir #t)])
      (loop (+ i 16 (word (+ i 12)))))))

(define (monitor-run! m worker notify)
  (define stop (semaphore-peek-evt (file-catalog-worker-cancel worker)))
  (define (stopped?) (sync/timeout 0 stop))
  (define ready (unsafe-fd->evt (monitor-fd m) 'read #f))
  (define buf (make-bytes 65536))
  (define (partial!)
    (define status (file-catalog-worker-status worker))
    (when (eq? (file-catalog-status-state (unbox status)) 'ready)
      (set-box! status (struct-copy file-catalog-status (unbox status)
                                    [state 'partial] [error "live-watch-limit"]))))
  (define (publish!) (with-handlers ([exn:fail? void]) (notify)))
  (dynamic-wind
    void
    (lambda ()
      (sync (thread-dead-evt (file-catalog-worker-thread worker)))
      (when (monitor-limited? m) (partial!) (publish!))
      (let loop ()
        (unless (or (stopped?) (eq? (sync stop ready) stop) (sync/timeout 0.08 stop))
          (define dirty (make-hash))
          ;; Bound each drain so an active build cannot starve cancellation.
          (for ([i (in-range 8)] #:break (stopped?))
            (define n (read-fd (monitor-fd m) buf (bytes-length buf)))
            (when (positive? n) (collect! m buf n dirty)))
          (define changed? #f)
          (let visit ([pending (hash-keys dirty)])
            (unless (or (null? pending) (stopped?))
              (define dir (car pending))
              (define next (cdr pending))
              (when (and (hash-has-key? (monitor-ids m) dir)
                         (directory-exists? dir) (not (link-exists? dir)))
                (when (reconcile-directory-in-catalog!
                       worker dir
                       #:children
                       (lambda (children)
                         (for ([child (in-list children)] #:break (stopped?))
                           (when (monitor-add! m child) (set! next (cons child next))))))
                  (set! changed? #t)))
              (sleep 0)
              (visit next)))
          (when (monitor-limited? m) (partial!))
          (when changed? (publish!))
          (loop))))
    (lambda () (monitor-close! m))))
