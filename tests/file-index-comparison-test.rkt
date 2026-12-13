#lang racket/base
(require rackunit racket/file
         "../app/core/file-index.rkt"
         "../app/core/file-index-import.rkt"
         "../app/core/file-index-store.rkt"
         "../app/core/file-index-comparison.rkt")
(test-case "compare identical catalog and expose divergence without changing search"
  (define dir (make-temporary-file "fulcrum-compare-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define db (build-path dir "index.sqlite3"))
      (define target (build-path dir "segments"))
      (check-true
       (file-index-upsert-hits! db
        '(("report.txt" . "/docs/report.txt")
          ("report-old.txt" . "/docs/report-old.txt")
          ("报告.txt" . "/docs/报告.txt"))))
      (import-file-catalog! db target #:windows? #f)
      (define snapshot (index-store-current (open-index-store target)))
      (define same (compare-file-index-query db snapshot " report "))
      (check-eq? (index-comparison-status same) 'ok)
      (check-equal? (index-comparison-sqlite-hits same)
                    (index-comparison-segment-hits same))
      (check-equal? (index-comparison-missing same) '())
      (check-equal? (index-comparison-extra same) '())
      (check-true (>= (index-comparison-sqlite-ms same) 0))
      (check-true (>= (index-comparison-segment-ms same) 0))
      (define pinyin (compare-file-index-query db snapshot "baogao"))
      (check-equal? (index-comparison-missing pinyin) '())
      (check-equal? (index-comparison-extra pinyin) '())
      (check-equal? (index-comparison-sqlite-hits pinyin)
                    (index-comparison-segment-hits pinyin))
      (define initials (compare-file-index-query db snapshot "bg"))
      (check-equal? (index-comparison-missing initials) '())
      (check-equal? (index-comparison-sqlite-hits initials)
                    (index-comparison-segment-hits initials))
      (check-true (file-index-rename! db "/docs/report.txt" "/docs/report-new.txt"))
      (define changed (compare-file-index-query db snapshot "report"))
      (check-equal? (index-comparison-missing changed) '("/docs/report-new.txt"))
      (check-equal? (index-comparison-extra changed) '("/docs/report.txt"))
      (check-equal? (index-comparison-sqlite-hits
                     (compare-file-index-query db snapshot "report" 0)) '()))
    (lambda () (delete-directory/files dir))))
