#lang racket/base
(require rackunit racket/file racket/string
         "../app/core/file-segment.rkt"
         "../app/core/file-segment-storage.rkt")
(test-case "full pinyin and initials are searchable without changing literal paths"
  (define paths
    '("/docs/报告.txt"
      "/docs/项目计划.md"
      "/docs/report.txt"
      "/docs/中文设计说明.pdf"))
  (define index (build-file-segment paths))
  (check-true
   (string-contains? (file-segment-pinyin-text "报告.txt")
                     (file-segment-pinyin-query "baogao")))
  (check-equal? (file-segment-search-pinyin-ids index "baogao") '(0))
  (check-equal? (file-segment-search-pinyin-ids index "bg") '(0))
  (check-equal? (file-segment-search-pinyin-ids index "gao") '())
  (check-equal? (file-segment-search-pinyin-ids index "txt bg") '())
  (check-equal? (file-segment-search-pinyin-ids index "xiangmu") '(1))
  (check-equal? (file-segment-search-pinyin-ids index "xm") '(1))
  (check-equal? (file-segment-search-pinyin-ids index "zhongwensheji") '(3))
  (check-equal? (file-segment-search-pinyin-ids index "notfound") '())
  (check-equal? (file-segment-search index "报告") '("/docs/报告.txt"))
  (check-equal? (file-segment-search-pinyin-ids index "report") '()))
(test-case "pinyin postings survive v3 storage roundtrip"
  (define dir (make-temporary-file "fulcrum-pinyin-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define path (build-path dir "index.bin"))
      (define index (build-file-segment '("/报告.txt" "/设计说明.txt")))
      (file-segment-save! index path)
      (define restored (file-segment-load path))
      (check-equal? (file-segment-search-pinyin-ids restored "baogao") '(0))
      (check-equal? (file-segment-search-pinyin-ids restored "sj") '(1)))
    (lambda () (delete-directory/files dir))))
