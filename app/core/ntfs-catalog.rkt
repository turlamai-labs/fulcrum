#lang racket/base
(require racket/string racket/list "windows-volume.rkt" "file-index.rkt")
(provide inventory-volume! mft-inventory!)

;; Keep only directory records between passes. Resolve each parent once.
;; Volume handles can read names beyond traversal permissions, so never
;; publish a name until its entire directory chain passes scope and ACL checks.
(define (mft-inventory! root enumerate! ignore? accessible? emit!)
  (define dirs (make-hash))
  (define seen (make-hash))
  (define (resolve id [depth 0])
    (when (> depth 256) (error 'mft "invalid parent chain"))
    (cond
      [(= 5 (bitwise-and id #xffffffffffff)) root]
      [else
       (hash-ref! seen id
         (lambda ()
           (define r (hash-ref dirs id (lambda () #f)))
           (and r (not (record-reparse? r))
                (let ([parent (resolve (record-parent r) (add1 depth))])
                  (and parent
                       (let ([dir (build-path parent (record-name r))])
                         (and (not (ignore? dir))
                              (or (accessible? (path->string dir))
                                  (error 'mft "inaccessible directory"))
                              dir)))))))]))
  (enumerate! (lambda (r)
                (when (record-directory? r)
                  (hash-set! dirs (record-id r) r))))
  (enumerate! (lambda (r)
                (unless (or (record-directory? r) (record-reparse? r)
                            (and (= 5 (bitwise-and (record-parent r) #xffffffffffff))
                                 (string-prefix? (record-name r) "$")))
                  (define parent (resolve (record-parent r)))
                  (when parent (emit! (build-path parent (record-name r))))))))

(define (decode text)
  (and text
       (let ([parts (map string->number (string-split text "/"))])
         (and (= 2 (length parts)) (andmap exact-nonnegative-integer? parts)
              (checkpoint (car parts) 0 (cadr parts))))))

;; Replay the two sides of moves by relisting their parents. A directory
;; rename can invalidate an entire subtree; rescan rather than guessing.
(define (inventory-volume! db root ignore? emit! reconcile! pause!)
  (define key (path->string root))
  (define previous (decode (index-checkpoint! db key)))
  (unless (index-checkpoint! db key #f) (error 'journal "cannot invalidate cursor"))
  (call-with-volume key
    (lambda (handle)
      (define now (volume-checkpoint (handle)))
      (define (pause)
        (pause!)
        (unless (valid-checkpoint? (volume-checkpoint (handle)) now)
          (error 'journal "volume or journal replaced")))
      (define incremental?
        (and (valid-checkpoint? now previous)
             (with-handlers ([exn:fail? (lambda (_) #f)])
               (define dirty (make-hash))
               (volume-changes! handle previous now
                 (lambda (parts r)
                   (define parent
                     (for/fold ([dir root]) ([name parts] #:break (not dir))
                       (define next (build-path dir name))
                       (and (not (ignore? next)) next)))
                   (when (and parent (not (ignore? (build-path parent (record-name r)))))
                     (when (record-directory? r) (error 'journal "directory change"))
                     (hash-set! dirty parent #t)))
                 pause)
               (for ([dir (in-hash-keys dirty)])
                 (unless (reconcile! dir) (error 'journal "failed reconciliation"))
                 (pause))
               #t)))
      (unless incremental?
        (mft-inventory! root (lambda (emit) (volume-enumerate! handle emit pause))
                        ignore? readable-directory? emit!))
      (unless (valid-checkpoint? (volume-checkpoint (handle)) now)
        (error 'journal "interrupted inventory"))
      (cons (if incremental? 'replay 'complete)
            (format "~a/~a" (checkpoint-id now) (checkpoint-next now))))))
