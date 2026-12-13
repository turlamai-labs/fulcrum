#lang racket/base
(require racket/list racket/string "file-index-path-table.rkt" "file-index-segment.rkt" "search-normalize.rkt")
(provide build-file-segment file-segment-count file-segment-ref
         file-segment-search file-segment-search-ids
         file-segment-search-pinyin-ids file-segment-pinyin-text file-segment-pinyin-query
         file-segment-posting-bytes file-segment-string-bytes
         file-segment-directory-count file-segment-export file-segment-import
         file-segment-export-short-postings
         file-segment-export-pinyin-postings file-segment-export-pinyin-short-postings)

;; Both components share the input ordinal. Preserve duplicate paths;
;; deduplication and ranking are responsibilities of the catalog layer.
(struct file-segment (paths names pinyin) #:transparent)
(define (file-segment-pinyin-text name)
  (define terms
    (remove-duplicates
     (append*
      (for/list ([variant (in-list (pinyin-variants name))])
        (filter (lambda (text) (not (string=? text "")))
                (list (car variant) (cdr variant)))))
     string=?))
  (if (null? terms)
      ""
      (string-append (string #\nul)
                     (string-join terms (string #\nul)))))

(define (build-file-segment paths #:windows? [windows? #f])
  (define table (build-path-table paths #:windows? windows?))
  (define count (path-table-count table))
  (define (name-ref id) (path-table-name table id))
  (define names (build-filename-segment/accessor count name-ref))
  ;; Keep romanized full readings and initials in a separate posting set.
  (define pinyin
    (build-filename-segment/accessor count
                                     (lambda (id) (file-segment-pinyin-text
                                                   (name-ref id)))))
  (file-segment table names pinyin))
(define (file-segment-count index)
  (path-table-count (file-segment-paths index)))
(define (file-segment-ref index id)
  (path-table-ref (file-segment-paths index) id))
(define (file-segment-search-ids index query #:limit [limit 256])
  (segment-infix-search (file-segment-names index) query #:limit limit))
(define (file-segment-pinyin-query query)
  (string-append (string #\nul) (string-foldcase query)))
(define (file-segment-search-pinyin-ids index query #:limit [limit 256])
  (if (string=? query "")
      '()
      (segment-infix-search (file-segment-pinyin index)
                            (file-segment-pinyin-query query) #:limit limit)))
(define (file-segment-search index query #:limit [limit 256])
  (for/list ([id (in-list (file-segment-search-ids index query #:limit limit))])
    (file-segment-ref index id)))
(define (file-segment-posting-bytes index)
  (+ (segment-posting-bytes (file-segment-names index))
     (segment-posting-bytes (file-segment-pinyin index))))
(define (file-segment-string-bytes index)
  (path-table-string-bytes (file-segment-paths index)))
(define (file-segment-directory-count index)
  (path-table-directory-count (file-segment-paths index)))

;; Keep storage framing separate from in-memory search representation.
(define (file-segment-export index)
  (define-values (pool dirs records)
    (path-table-export (file-segment-paths index)))
  (values pool dirs records (segment-export-postings (file-segment-names index))))

(define (file-segment-export-short-postings index)
  (segment-export-short-postings (file-segment-names index)))
(define (file-segment-export-pinyin-postings index)
  (segment-export-postings (file-segment-pinyin index)))
(define (file-segment-export-pinyin-short-postings index)
  (segment-export-short-postings (file-segment-pinyin index)))

(define (file-segment-import pool dirs records postings
                            #:short-postings [short #f]
                            #:pinyin-postings [pinyin-postings #f]
                            #:pinyin-short-postings [pinyin-short #f])
  (define table (path-table-import pool dirs records))
  (define count (path-table-count table))
  (define (name-ref id) (path-table-name table id))
  (define pinyin-ref
    (lambda (id) (file-segment-pinyin-text (name-ref id))))
  (file-segment
   table
   (segment-import-postings/accessor count name-ref postings #:short-postings short)
   (if pinyin-postings
       (segment-import-postings/accessor count pinyin-ref pinyin-postings
                                         #:short-postings pinyin-short)
       (build-filename-segment/accessor count pinyin-ref))))
