#lang racket/base
(require rackunit racket/file "../app/core/file-query.rkt" "../app/core/file-index.rkt")
(define (matches q name path)
  ((file-filter-matches? (compile-file-query q)) name path))
(test-case "literal filenames stay out of advanced mode"
  (for ([q '("main.c" "a b" "D:\\work" "*.c" "[]")])
    (check-false (advanced-query? q))))
(test-case "patterns, scopes and quoting"
  (check-true (matches "glob:main.?" "MAIN.C" "/main.c"))
  (check-true (matches "re:^mai+n\\.c$" "maiin.c" "/src/maiin.c"))
  (check-false (matches "re:^mai+n\\.c$" "main.cpp" "/src/main.cpp"))
  (check-true (matches "literal:\"我的 应用\" ext:C" "我的 应用.c" "/src/我的 应用.c"))
  (check-true (matches "path:src/main in:\"D:\\My Files\"" "main.c" "d:\\My Files\\src\\main.c"))
  (check-true (matches "in:\\\\server\\share glob:*.c" "main.c" "\\\\server\\share\\main.c"))
  (check-false (matches "in:/src" "main.c" "/src2/main.c"))
  (for ([q '("re:(a+)+$" "re:a**" "re:" "glob:\"unclosed" "name:foo name:bar" "type:folder")])
    (check-exn exn:fail:user? (lambda () (compile-file-query q)))))
(test-case "read-only catalog, range scans and cancellation"
  (define dir (make-temporary-file "query-~a" 'directory))
  (define db (build-path dir "index.sqlite"))
  (dynamic-wind void
    (lambda ()
      (file-index-upsert-hits! db '(("main.c" . "/src/main.c") ("README" . "/README")))
      (for ([q '("glob:ma*.c" "in:/src ext:c" "re:^main\\.c$" "literal:main.c")])
        (check-equal? (map car (query-page-hits (query-catalog db (compile-file-query q) #:budget-ms 2000))) '("main.c")))
      (check-true (query-page-partial? (query-catalog db (compile-file-query "glob:*") #:cancel always-evt)))
      (check-true (query-page-partial? (query-catalog db (compile-file-query "glob:*") #:budget-ms 0))))
    (lambda () (delete-directory/files dir))))
