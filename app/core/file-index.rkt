#lang racket/base

;; Fulcrum's persistent filename index.
;;
;; This storage slice implements the queries SQLite's ordinary B-tree can
;; answer predictably at million-file scale: exact name, exact stem, and
;; filename prefix. Windows also queries resident substring and pinyin
;; postings, merging paths that have not yet been packed into a segment.
;; A missing or corrupt segment falls back to SQLite. Platform indexes are the
;; candidate source for scopes the catalog does not walk and for content
;; queries; the Racket backend remains the owner of merging and ranking.

(require db
         racket/file
         racket/list
         racket/path
         racket/set
         racket/sequence
         racket/string
         "path-normalize.rkt"
         "file-search-segments.rkt"
         "search-normalize.rkt")

(provide index-checkpoint! start-index-segments! stop-segments!
         file-index-count
         (struct-out file-index-query)
         file-index-page
         file-index-exact-page
         file-index-search/status
         file-index-search
         file-index-upsert-hits!
         file-index-upsert-scan-hits!
         file-index-seed-roots!
         file-index-reconcile-directory!
         file-index-finish-scan!
         file-index-remove-paths!
         file-index-rename!
         call-with-file-index-paths)

;; Distinguish a successful empty lookup from an inaccessible/failed cache.
;; Consumers can still use file-index-search for the historical list API.
(struct file-index-query (hits status) #:transparent)

;; Schema 5 stores one canonical Windows path spelling (backslashes).
;; Schema 4 let SYSTEMINDEX's forward-slash file: URLs seed a second row
;; for a file the scan already held in backslash form — duplicate results
;; that reconcile's prefix scans could never prune. The index is an
;; explicitly rebuildable cache, so the version bump rebuilds it once and
;; clears the legacy mixed-spelling rows.
(define schema-version 5)
(define max-candidates 256)

(define (fold text)
  (string-foldcase text))

;; Escape LIKE metacharacters so a query containing % or _ matches
;; literally; the SQL statements declare ESCAPE '\'.
(define (like-escape text)
  (regexp-replace* #px"[\\\\%_]" text
                   (lambda (match) (string-append "\\" match))))

(define (portable-file-name path)
  (define pieces (regexp-split #px"[/\\\\]+" path))
  (if (null? pieces) path (last pieces)))

(define (corrupt-database-error? exn)
  (regexp-match? #px"(?i:not a database|database disk image is malformed)"
                 (exn-message exn)))

(define (sidecar-path path suffix)
  (string->path (string-append (path->string path) suffix)))

(define (remove-index-files! path)
  ;; This database is explicitly a rebuildable cache. Limit recovery to the
  ;; exact index path and SQLite's two exact sidecar names.
  (for ([candidate (in-list (list path
                                  (sidecar-path path "-wal")
                                  (sidecar-path path "-shm")))])
    (with-handlers ([exn:fail:filesystem? (lambda (_) (void))])
      (when (file-exists? candidate) (delete-file candidate)))))

(define (initialize! connection)
  (query-exec connection "PRAGMA busy_timeout = 1000")
  (query-exec connection "PRAGMA journal_mode = WAL")
  (query-exec connection "PRAGMA synchronous = NORMAL")
  ;; Memory-map the database for read-heavy scans. The SQLite bundled
  ;; with Racket's db lib (3.36) reads pages through the VFS one pread
  ;; at a time: on a real 518k-row / 282 MB index the infix LIKE scan
  ;; took ~2.7 s per query; with mmap the same scan takes ~0.6 s on the
  ;; same machine. This reserves address space, not committed RAM, and
  ;; is compatible with WAL. Per-connection, like the pragmas above.
  (query-exec connection "PRAGMA mmap_size = 300000000")
  (define version (query-value connection "PRAGMA user_version"))
  (unless (= version schema-version)
    (call-with-transaction
     connection
     (lambda ()
       ;; Re-check under the write lock. A concurrent connection can migrate
       ;; (and commit scan rows) between the read above and this transaction
       ;; acquiring the lock; dropping the tables then would erase the first
       ;; root's freshly committed rows — the packaged first launch lost its
       ;; Desktop root exactly this way.
       (unless (= (query-value connection "PRAGMA user_version") schema-version)
         (query-exec connection "DROP TABLE IF EXISTS search_segments")
         (query-exec connection "DROP TABLE IF EXISTS journal_cursors")
         (query-exec connection "DROP TABLE IF EXISTS files")
         (query-exec connection "DROP TABLE IF EXISTS file_pinyin")
         (query-exec connection "DROP TABLE IF EXISTS roots")
         (query-exec
          connection
          "CREATE TABLE roots (id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE)")
         (query-exec
          connection
          (string-append
           "CREATE TABLE files ("
           "path TEXT PRIMARY KEY NOT NULL,"
           "name TEXT NOT NULL,"
           "folded_name TEXT NOT NULL,"
           "root_id INTEGER NOT NULL DEFAULT 0,"
           "generation INTEGER NOT NULL DEFAULT 0"
           ") WITHOUT ROWID"))
         (query-exec
          connection
          (string-append
           "CREATE TABLE file_pinyin ("
           "path TEXT NOT NULL,"
           "term TEXT NOT NULL,"
           "PRIMARY KEY(path,term)"
           ") WITHOUT ROWID"))
         (query-exec connection
                     "CREATE INDEX files_name_prefix ON files(folded_name, path)")
         (query-exec connection
                     "CREATE INDEX file_pinyin_prefix ON file_pinyin(term,path)")
         (query-exec
          connection
          (string-append
           "CREATE TRIGGER files_delete_pinyin AFTER DELETE ON files "
           "BEGIN DELETE FROM file_pinyin WHERE path=OLD.path; END"))
         (query-exec
          connection
          (string-append
           "CREATE TRIGGER files_rename_pinyin AFTER UPDATE OF path,name ON files "
           "WHEN OLD.path <> NEW.path OR OLD.name <> NEW.name "
           "BEGIN DELETE FROM file_pinyin WHERE path=OLD.path; END"))
         (query-exec connection (format "PRAGMA user_version = ~a" schema-version))))))
  ;; A current-version database can predate the index if creation was
  ;; interrupted. These statements are idempotent and cheap at open time.
  (query-exec connection
              "CREATE INDEX IF NOT EXISTS files_name_prefix ON files(folded_name, path)")
  (query-exec
   connection
   (string-append
    "CREATE TABLE IF NOT EXISTS file_pinyin ("
    "path TEXT NOT NULL, term TEXT NOT NULL, PRIMARY KEY(path,term)"
    ") WITHOUT ROWID"))
  (query-exec connection
              "CREATE INDEX IF NOT EXISTS file_pinyin_prefix ON file_pinyin(term,path)")
  (query-exec
   connection
   (string-append
    "CREATE TRIGGER IF NOT EXISTS files_delete_pinyin AFTER DELETE ON files "
    "BEGIN DELETE FROM file_pinyin WHERE path=OLD.path; END"))
  (query-exec
   connection
   (string-append
    "CREATE TRIGGER IF NOT EXISTS files_rename_pinyin AFTER UPDATE OF path,name ON files "
    "WHEN OLD.path <> NEW.path OR OLD.name <> NEW.name "
    "BEGIN DELETE FROM file_pinyin WHERE path=OLD.path; END")))

(define (connect path)
  (define parent (path-only path))
  (when parent (make-directory* parent))
  (define connection (sqlite3-connect #:database path #:mode 'create))
  (with-handlers ([exn:fail?
                   (lambda (exn)
                     (disconnect connection)
                     (raise exn))])
    (initialize! connection)
    connection))

;; One connect+initialize at a time per process. On a fresh database the
;; first scan flush and the first search open connections concurrently;
;; without serialization both can enter the schema migration, or trip the
;; corrupt-recovery on a half-created file, and erase the first root's
;; committed rows. The in-transaction version re-check covers other
;; processes sharing the same index path.
(define initialize-lock (make-semaphore 1))

(define (start-index-segments! path [ready-evt always-evt])
  (start-segments! path (lambda () (call-with-semaphore initialize-lock (lambda () (connect path)))) ready-evt))

(define (call-with-index path default proc [recovery? #t])
  (with-handlers
      ([exn:fail?
        (lambda (exn)
          (if (and recovery? (corrupt-database-error? exn))
              (begin
                (remove-index-files! path)
                (call-with-index path default proc #f))
              default))])
    (define connection
      (call-with-semaphore initialize-lock (lambda () (connect path))))
    (dynamic-wind
      void
      (lambda () (proc connection))
      (lambda () (disconnect connection)))))

;; A warm lookup needs neither a writer connection nor the global schema
;; initialization lock. Open a short-lived read-only connection instead;
;; retain the original initialization/recovery path for cold, old, corrupt,
;; or incomplete caches, and for filesystems without read-only WAL support.
;; No connection is retained across queries or index replacement.
(define (call-with-query-index path proc)
  (define warm-result
    (and (file-exists? path)
         (with-handlers ([exn:fail? (lambda (_) #f)])
           (define connection
             (sqlite3-connect #:database path #:mode 'read-only))
           (dynamic-wind
             void
             (lambda ()
               (query-exec connection "PRAGMA busy_timeout = 1000")
               (query-exec connection "PRAGMA mmap_size = 300000000")
               (and (= (query-value connection "PRAGMA user_version")
                       schema-version)
                    (proc connection)))
             (lambda () (disconnect connection))))))
  ;; An empty list is a successful result in Racket, not a cache failure.
  (if warm-result warm-result (call-with-index path #f proc)))

;; Experimental export for a derived immutable index. Never initialize,
;; migrate, repair or delete the authoritative SQLite cache here. Consume
;; the sequence inside the callback; the connection closes even on error.
;; A single SELECT cursor observes one SQLite read snapshot. The callback
;; must not retain the sequence or use it from another thread.
(define (call-with-file-index-paths path consume)
  (define connection (sqlite3-connect #:database path #:mode 'read-only))
  (dynamic-wind
    void
    (lambda ()
      (query-exec connection "PRAGMA busy_timeout = 1000")
      (unless (= (query-value connection "PRAGMA user_version") schema-version)
        (raise-user-error 'call-with-file-index-paths "unsupported catalog schema"))
      (consume (in-query connection "SELECT path FROM files ORDER BY path")))
    (lambda () (disconnect connection))))

(define (valid-hit? hit)
  (and (pair? hit) (string? (car hit)) (string? (cdr hit))))

(define (name-pinyin-terms name)
  (remove-duplicates
   (filter (lambda (term) (not (string=? term "")))
           (append*
            (for/list ([variant (in-list (pinyin-variants name))])
              (list (car variant) (cdr variant)))))
   string=?))

(define (insert-pinyin-terms! connection statement path name)
  (for ([term (in-list (name-pinyin-terms name))])
    (query-exec connection statement path term)))

(define (file-index-upsert-hits! path hits)
  (call-with-index
   path #f
   (lambda (connection)
     (define upsert
       (prepare
        connection
        (string-append
         "INSERT INTO files(path,name,folded_name) VALUES(?,?,?) "
         "ON CONFLICT(path) DO UPDATE SET "
         "name=excluded.name, folded_name=excluded.folded_name")))
     (define insert-pinyin
       (prepare connection
                "INSERT OR IGNORE INTO file_pinyin(path,term) VALUES(?,?)"))
     (call-with-transaction
      connection
      (lambda ()
        (for ([hit (in-list hits)] #:when (valid-hit? hit))
          (define name (car hit))
          (define full-path (normalize-file-path (cdr hit)))
          (query-exec connection upsert
                      full-path name (fold name))
          (insert-pinyin-terms! connection insert-pinyin full-path name))))
     #t)))

(define (root-id connection root)
  (query-exec connection "INSERT OR IGNORE INTO roots(path) VALUES(?)" root)
  (query-value connection "SELECT id FROM roots WHERE path = ?" root))

;; Scan writes carry a root and generation. A completed scan can therefore
;; remove paths that disappeared without touching platform-learned rows or a
;; different root. Interrupted scans never call finish and never prune.
(define (file-index-upsert-scan-hits! path root generation hits)
  (file-index-seed-roots! path (list (list root generation hits))))

;; Commit the first slice from all roots together. Do not hold the write
;; lock during enumeration. Never use a partial seed to prune a root.
(define (file-index-seed-roots! path groups)
  (call-with-index
   path #f
   (lambda (connection)
     ;; Amortize the Racket/SQLite transition. 128 x 5 bindings also fit
     ;; older SQLite runtimes with the 999-variable default.
     (define statements (make-hash))
     (define (upsert size)
       (hash-ref! statements size
         (lambda ()
           (prepare connection
             (string-append
              "INSERT INTO files(path,name,folded_name,root_id,generation) VALUES "
              (string-join (make-list size "(?,?,?,?,?)") ",")
              " ON CONFLICT(path) DO UPDATE SET name=excluded.name, "
              "folded_name=excluded.folded_name, root_id=excluded.root_id, "
              "generation=excluded.generation")))))
     (define insert-pinyin
       (prepare connection
                "INSERT OR IGNORE INTO file_pinyin(path,term) VALUES(?,?)"))
     (call-with-transaction
      connection
      (lambda ()
        (for ([group (in-list groups)])
          (define rid (root-id connection (car group)))
          (define generation (cadr group))
          (for ([chunk (in-slice 128 (filter valid-hit? (caddr group)))])
            (define rows
              (for/list ([hit (in-list chunk)])
                (list (normalize-file-path (cdr hit)) (car hit) (fold (car hit)) rid generation)))
            (apply query-exec connection (upsert (length rows)) (append* rows))
            (for ([row rows])
              (insert-pinyin-terms! connection insert-pinyin (car row) (cadr row))))))
      #:option 'immediate)
     #t)))

(define sep-string
  (if (eq? (system-type 'os) 'windows) "\\" "/"))

;; Directory prefixes end with an ASCII separator. Incrementing that
;; separator gives an exclusive upper bound for the entire subtree under
;; SQLite's BINARY ordering, including names containing maximal Unicode.
;; Unlike substr(path,...), these predicates can seek on the path primary key.
(define (directory-prefix-upper prefix)
  (define last-index (sub1 (string-length prefix)))
  (string-append (substring prefix 0 last-index)
                 (string (integer->char
                          (add1 (char->integer (string-ref prefix last-index)))))))

(define (file-index-reconcile-directory! path root generation
                                         dir file-hits child-dirs)
  (call-with-index
   path #f
   (lambda (connection)
     (define rid (root-id connection root))
     ;; A drive-root directory already ends in a separator ("C:\");
     ;; appending another builds a double-separator prefix that never
     ;; matches the single-separator paths stored in the index.
     (define dir-string (path->string (simple-form-path dir)))
     (define prefix
       (if (or (string-suffix? dir-string "\\")
               (string-suffix? dir-string "/"))
           dir-string
           (string-append dir-string sep-string)))
     (define prefix-len (string-length prefix))
     (define prefix-upper (directory-prefix-upper prefix))
     (define fresh-children
       (for/set ([child (in-list child-dirs)])
         (path->string (simple-form-path child))))
     (call-with-transaction
      connection
      (lambda ()
        (define upsert
          (prepare
           connection
           (string-append
            "INSERT INTO files(path,name,folded_name,root_id,generation) VALUES(?,?,?,?,?) "
            "ON CONFLICT(path) DO UPDATE SET "
            "name=excluded.name, folded_name=excluded.folded_name, "
            "root_id=excluded.root_id, generation=excluded.generation")))
        (define insert-pinyin
          (prepare connection
                   "INSERT OR IGNORE INTO file_pinyin(path,term) VALUES(?,?)"))
        (for ([hit (in-list file-hits)] #:when (valid-hit? hit))
          (define full-path (normalize-file-path (cdr hit)))
          (query-exec connection upsert
                      full-path (car hit) (fold (car hit)) rid generation)
          (insert-pinyin-terms! connection insert-pinyin full-path (car hit)))
        ;; Direct children with indexed rows under this directory.
        ;; Platform-learned rows (root_id 0, seeded from OS search results)
        ;; are included: a watcher reconcile is the only chance to prune a
        ;; SYSTEMINDEX-learned file that was later deleted, and re-upserting
        ;; a still-present one adopts it into the scanned root.
        (define indexed-children
          (for/set ([row (in-query
                          connection
                          "SELECT path FROM files WHERE root_id IN (0, ?) AND path >= ? AND path < ?"
                          rid prefix prefix-upper)])
            (define rest (substring row prefix-len))
            (path->string
             (simple-form-path
              (string-append prefix
                             (car (regexp-split #px"[/\\\\]+" rest)))))))

        ;; A child that is in neither the fresh listing's files nor its
        ;; directories has vanished: remove its exact row (vanished
        ;; file) and its whole indexed subtree (vanished directory).
        ;; The listing — captured once, before these checks — is the
        ;; authority: a just-deleted file can sit in Windows
        ;; delete-pending state, where file-exists? still answers #t
        ;; while another process (antivirus, an indexer) holds a handle
        ;; to it, and trusting that here made prune skip deleted rows
        ;; for whole test budgets on CI.
        (define fresh-files
          (for/set ([hit (in-list file-hits)] #:when (valid-hit? hit))
            (normalize-file-path (cdr hit))))
        (when (getenv "FULCRUM_INDEX_DEBUG")
          (eprintf "[idx-debug] dir=~s prefix=~s rows=~a fresh-files=~a fresh-children=~a\n"
                   dir prefix (set-count indexed-children)
                   (set-count fresh-files) (set-count fresh-children)))
        (define stale
          (for/set ([child (in-set indexed-children)]
                    #:unless (or (set-member? fresh-children child)
                                 (set-member? fresh-files child)))
            child))
        (when (getenv "FULCRUM_INDEX_DEBUG")
          (eprintf "[idx-debug] stale=~a deletes=~a\n"
                   (set-count stale)
                   (length (set->list stale))))
        (for ([child (in-set stale)])
          (define child-prefix
            (string-append (path->string (simple-form-path child))
                           sep-string))
          (define child-prefix-upper (directory-prefix-upper child-prefix))
          (for ([row (in-query
                      connection
                      "SELECT path FROM files WHERE root_id IN (0, ?) AND path >= ? AND path < ?"
                      rid child-prefix child-prefix-upper)])
             (query-exec connection "DELETE FROM files WHERE path = ?" row))
           (query-exec connection "DELETE FROM files WHERE root_id IN (0, ?) AND path = ?"
                       rid (path->string (simple-form-path child))))
     #t)))))
(define (file-index-finish-scan! path root generation)
  (call-with-index
   path #f
   (lambda (connection)
     (define rid
       (query-maybe-value connection "SELECT id FROM roots WHERE path = ?" root))
     (when rid
       (query-exec connection
                   "DELETE FROM files WHERE root_id = ? AND generation <> ?"
                   rid generation))
     #t)))

(define (file-index-count path)
  (call-with-index path 0
                   (lambda (connection)
                       (query-value connection "SELECT count(*) FROM files"))))

(define (row->hit row)
  (cons (vector-ref row 0) (vector-ref row 1)))

;; A full prefix page can end in the middle of one drive's main.c rows.
;; Seek to the next letter on the existing (folded_name,path) B-tree.
;; No filesystem probes, DISTINCT scan or per-drive full-table sorts.
(define (drive-representatives connection q stop? accept?)
  (define seek
    (prepare connection
             (string-append
              "SELECT name,path FROM files WHERE folded_name=? AND path>=? AND path<? "
              "ORDER BY path LIMIT 1")))
  (define (range-hits start end)
    (let loop ([letter start])
      (define row
        (and (char<=? letter end) (not (stop?))
             (query-maybe-row connection seek q (string letter #\:)
                              (string end #\;))))
      (cond
        [(not row) '()]
        [else
         (define hit (row->hit row))
         (define keep? (accept? hit))
         (define next (integer->char (add1 (char->integer (string-ref (cdr hit) 0)))))
         (if keep? (cons hit (loop next)) (loop next))])))
  (append (range-hits #\A #\Z) (range-hits #\a #\z)))

(define (file-index-page connection hits limit
                         #:stop? [stop? (lambda () #f)]
                         #:accept? [accept? (lambda (_hit) #t)])
  ;; The cut can split any run of identical names, not just a literal
  ;; query. Seek by the actual filename at the boundary, using the same
  ;; B-tree for stems, prefixes, infixes, pinyin and filtered searches.
  (define page (take hits (min limit (length hits))))
  (define boundary (and (pair? page) (= (length page) limit) (last page)))
  (define extra
    (if (and boundary (windows-path-form? (cdr boundary))
             (for/or ([hit (in-list page)])
               (and (not (eq? hit boundary)) (string-ci=? (car hit) (car boundary)))))
        (drive-representatives connection (fold (car boundary)) stop? accept?)
        '()))
  (define candidates
    (if (null? extra) page
        (remove-duplicates (append page extra) string=?
                           #:key (lambda (hit) (file-path-key (cdr hit))))))
  (take (spread-drive-hits candidates) (length page)))

(define (file-index-exact-page path name page size)
  ;; Partition exact hits before ranking. Reserve one path per drive on
  ;; page one, excluding those paths from every subsequent range. LIMIT
  ;; and OFFSET apply to this filename's B-tree range only. Read one extra
  ;; row for the next-page indicator, without COUNT or a full catalog sort.
  (define q (fold name))
  (and path (file-exists? path)
       (call-with-query-index
        path
        (lambda (conn)
          (call-with-transaction
           conn
           (lambda ()
             (define reps
               (drive-representatives conn q (lambda () #f) (lambda (_hit) #t)))
             (define skip (max 0 (- (* (sub1 page) size) (length reps))))
             (define front (if (= page 1) reps '()))
             (define sql
               (string-append
                "SELECT name,path FROM files WHERE folded_name=? "
                (if (null? reps) ""
                    (string-append "AND path NOT IN ("
                                   (string-join (make-list (length reps) "?") ",") ") "))
                "ORDER BY path LIMIT ? OFFSET ?"))
             (define rows
               (apply query-rows conn sql q
                      (append (map cdr reps) (list (- (add1 size) (length front)) skip))))
             (append front (map row->hit rows))))))))

(define (file-index-search/status path query [limit 8] #:fill-limit [fill-limit limit])
  (define q (fold (string-trim query)))
  (cond
    [(or (string=? q "") (<= limit 0))
     (file-index-query '() 'ok)]
    [(first-segment-hits path q (min max-candidates limit))
     => (lambda (hits) (file-index-query hits 'ok))]
    [else
     (define hits
       (call-with-query-index path
         (lambda (connection)
           (call-with-transaction connection
             (lambda () (lookup-index-hits connection path q limit fill-limit))))))
     (if hits (file-index-query hits 'ok) (file-index-query '() 'error))]))

(define (lookup-index-hits connection path q limit fill-limit)
  (define bound (min limit max-candidates))
  (define segments (segment-lookup path connection q bound))
  ;; Appending the greatest Unicode scalar creates an exclusive upper
  ;; bound for every string beginning with q under SQLite BINARY order.
  (define upper (string-append q "\U0010FFFF"))
  ;; q." through q/ is the exact-stem-with-extension range. Query it
  ;; separately so report.md cannot be crowded out by thousands of
  ;; report-* names, while both statements still stop on the B-tree
  ;; instead of sorting an entire one-character prefix.
  (define stem-rows
    (query-rows
     connection
     "SELECT name,path FROM files WHERE folded_name >= ? AND folded_name < ? ORDER BY folded_name,path LIMIT ?"
     (string-append q ".") (string-append q "/")
     (min limit max-candidates)))
  (define prefix-rows
    (query-rows
     connection
     "SELECT name,path FROM files WHERE folded_name >= ? AND folded_name < ? ORDER BY folded_name,path LIMIT ?"
     q upper (min limit max-candidates)))
  (define pinyin-rows
    (append
     (if segments (cdr segments) '())
     (query-rows
      connection
      (string-append
       "SELECT files.name,files.path FROM file_pinyin "
       "JOIN files ON files.path=file_pinyin.path "
       "WHERE file_pinyin.term >= ? AND file_pinyin.term < ? "
       (if segments "AND files.segment=0 " "")
       "ORDER BY file_pinyin.term,files.path LIMIT ?")
      q upper bound)))
  ;; The prefix range is already sorted by folded_name, so literal
  ;; full-name matches occur first. Promote them before the stem
  ;; tier before sampling any drives hidden by the prefix limit.
  ;; Otherwise report.txt.bak can displace report.txt at limit 1.
  (define exact-rows
    (filter (lambda (row) (string=? (fold (vector-ref row 0)) q))
            prefix-rows))
  (define base-hits
    (remove-duplicates
     (append (map row->hit exact-rows)
             (map row->hit stem-rows)
             (map row->hit prefix-rows)
             (map row->hit pinyin-rows))
     string=?
     #:key (lambda (hit) (file-path-key (cdr hit)))))
  ;; Use the live delta alongside resident postings. One-character
  ;; queries stay prefix-only to avoid matching most of the disk.
  (define infix-rows
    ;; A visible page can be full long before the ranking pool is.
    (if (and (< (length base-hits) (min limit fill-limit))
             (>= (string-length q) 2))
        (append
         (if segments (car segments) '())
         (query-rows
          connection
          (string-append "SELECT name,path FROM files "
                         (if segments "INDEXED BY files_pending WHERE segment=0 AND " "WHERE ")
                         "folded_name LIKE ? ESCAPE '\\' ORDER BY folded_name,path LIMIT ?")
          (string-append "%" (like-escape q) "%") bound))
        '()))
  (define hits
    (remove-duplicates
     (append base-hits (map row->hit infix-rows))
     string=?
     #:key (lambda (hit) (file-path-key (cdr hit)))))
  (file-index-page connection hits limit))

(define (file-index-search path query [limit 8])
  (file-index-query-hits (file-index-search/status path query limit)))

(define (file-index-remove-paths! path paths)
  (call-with-index
   path #f
   (lambda (connection)
     (call-with-transaction
      connection
      (lambda ()
        (for ([full-path (in-list paths)] #:when (string? full-path))
          (query-exec connection "DELETE FROM files WHERE path = ?"
                      (normalize-file-path full-path)))))
     #t)))

(define (file-index-rename! path old-path new-path)
  (define old-normalized (normalize-file-path old-path))
  (define new-normalized (normalize-file-path new-path))
  (call-with-index
   path #f
   (lambda (connection)
     (call-with-transaction
      connection
      (lambda ()
        (query-exec connection "DELETE FROM files WHERE path = ?" old-normalized)
        (define name (portable-file-name new-normalized))
        (define insert-pinyin
          (prepare connection
                   "INSERT OR IGNORE INTO file_pinyin(path,term) VALUES(?,?)"))
        (query-exec
         connection
         (string-append
          "INSERT INTO files(path,name,folded_name) VALUES(?,?,?) "
          "ON CONFLICT(path) DO UPDATE SET "
          "name=excluded.name, folded_name=excluded.folded_name")
         new-normalized name (fold name))
        (insert-pinyin-terms! connection insert-pinyin new-normalized name)))
     #t)))

;; Checkpoints live in the catalog itself so recovery cannot orphan a
;; cursor that would skip a required full inventory on a new database.
(define (index-checkpoint! path root [next 'read])
  (call-with-index path #f
    (lambda (c)
      (query-exec c "CREATE TABLE IF NOT EXISTS journal_cursors (root TEXT PRIMARY KEY, cursor TEXT NOT NULL)")
      (cond
        [(eq? next 'read) (query-maybe-value c "SELECT cursor FROM journal_cursors WHERE root=?" root)]
        [next (query-exec c "INSERT OR REPLACE INTO journal_cursors VALUES(?,?)" root next) #t]
        [else (query-exec c "DELETE FROM journal_cursors WHERE root=?" root) #t]))))
