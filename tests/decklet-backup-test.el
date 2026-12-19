;;; decklet-backup-test.el --- Tests for decklet-backup.el -*- lexical-binding: t; -*-

;;; Code:

(require 'decklet-test-helpers)

;;; Pruning

(ert-deftest decklet-test-backup-prune-keeps-newest-max-count ()
  "Pruning keeps the newest `decklet-backup-prune-max-count' backup pairs.
Each pruned database backup takes its review-log backup with it.  A nil
limit disables pruning and keeps every file."
  (decklet-test--with-temp-db
    (let ((backup-dir (decklet-backup--directory)))
      (make-directory backup-dir t)
      (dolist (day '("01" "02" "03"))
        (dolist (name '("decklet-202501%sT010101Z.sqlite"
                        "review-log-202501%sT010101Z.jsonl"))
          (decklet-test--touch
           (expand-file-name (format name day) backup-dir))))
      (let ((decklet-backup-prune-max-count nil))
        (decklet-backup--prune-pairs)
        (should (= 6 (length (directory-files backup-dir nil "\\`[^.]")))))
      (let ((decklet-backup-prune-max-count 2))
        (decklet-backup--prune-pairs)
        (should (equal (directory-files backup-dir nil "\\`[^.]")
                       '("decklet-20250102T010101Z.sqlite"
                         "decklet-20250103T010101Z.sqlite"
                         "review-log-20250102T010101Z.jsonl"
                         "review-log-20250103T010101Z.jsonl")))))))

;;; Backup

(ert-deftest decklet-test-backup-skips-when-unchanged ()
  "A backup with no DB change since the last one adds no new file.
Each backup gets its own timestamp, so a backup that was not skipped
would show up as a second file."
  (decklet-test--with-temp-db
    (let ((stamps '("20260101T000001Z" "20260101T000002Z" "20260101T000003Z")))
      (cl-letf (((symbol-function 'decklet-backup--timestamp)
                 (lambda () (pop stamps))))
        (decklet-add-card "backup-word")
        (decklet-db-backup)
        (decklet-db-backup)
        (should (= 1 (length (decklet-backup--files))))
        (decklet-add-card "another-word")
        (set-file-times (decklet-db-file) (time-add (current-time) 5))
        (decklet-db-backup)
        (should (= 2 (length (decklet-backup--files))))))))

(ert-deftest decklet-test-backup-pairs-database-with-review-log ()
  "Every backup writes the database together with a copy of the review log.
A deck with no review history still gets an empty log copy, so the
backup can be restored."
  (decklet-test--with-temp-db
    (decklet-add-card "unrated")
    (decklet-db-backup)
    (should (string-empty-p
             (decklet-test--file-string
              (decklet-backup--matching-log-file
               (car (decklet-backup--files))))))
    (decklet-rate-card (decklet-test--card-id "unrated") 3)
    (set-file-times (decklet-db-file) (time-add (current-time) 5))
    (decklet-db-backup)
    (should (string= (decklet-test--file-string
                      (decklet-backup--matching-log-file
                       (car (decklet-backup--files))))
                     (decklet-test--file-string (decklet-review-log-file))))))

;;; Restore

(defun decklet-backup-test--seed-pair
    (backup-dir &optional db-body log-body timestamp)
  "Write a timestamped backup pair in BACKUP-DIR with DB-BODY and LOG-BODY.
When LOG-BODY is `:omit', skip writing the review-log backup.
TIMESTAMP defaults to \"20260101T010101Z\"."
  (make-directory backup-dir t)
  (let* ((stamp (or timestamp "20260101T010101Z"))
         (db-backup (expand-file-name (format "decklet-%s.sqlite" stamp)
                                      backup-dir))
         (log-backup (expand-file-name (format "review-log-%s.jsonl" stamp)
                                       backup-dir)))
    (decklet-test--touch db-backup (or db-body "backup-payload"))
    (set-file-times db-backup (date-to-time "2026-01-01T01:01:01Z"))
    (unless (eq log-body :omit)
      (decklet-test--touch log-backup (or log-body "log-payload")))))

(defun decklet-backup-test--run-restore ()
  "Run `decklet-db-restore', choosing the default backup and confirming."
  (cl-letf (((symbol-function 'decklet-backup--read-choice)
             (lambda (_choices default) default))
            ((symbol-function 'yes-or-no-p) (lambda (_p) t)))
    (decklet-db-restore)))

(ert-deftest decklet-test-backup-restore-refuses-unsafe-states ()
  "Restore refuses and leaves the DB untouched across all unsafe states.
Covers an open session buffer, a refusing pre-connect hook, and a
backup missing its paired review log."
  ;; Open session buffer keeps the connection and DB intact.
  (decklet-test--with-temp-db
    (decklet-db--ensure)
    (let ((before (decklet-test--file-string (decklet-db-file))))
      (decklet-backup-test--seed-pair (decklet-backup--directory))
      (decklet-test--with-temp-buffers (buf)
        (with-current-buffer buf (decklet-register-session-buffer))
        (should-error (decklet-backup-test--run-restore) :type 'user-error)
        (should decklet-db--conn)
        (should (string= before (decklet-test--file-string (decklet-db-file)))))))
  ;; Refusing pre-connect hook aborts before overwriting the DB.
  (decklet-test--with-temp-db
    (decklet-add-card "live-word")
    (let ((before (decklet-test--file-string (decklet-db-file)))
          (decklet-db-pre-connect-hook
           (list (lambda () (user-error "Sync busy")))))
      (decklet-backup-test--seed-pair (decklet-backup--directory))
      (should-error (decklet-backup-test--run-restore) :type 'user-error)
      (should (string= before (decklet-test--file-string (decklet-db-file))))))
  ;; Missing paired review log refuses without creating a DB.
  (decklet-test--with-temp-db
    (decklet-backup-test--seed-pair (decklet-backup--directory)
                                    "backup-payload" :omit)
    (should-error (decklet-backup-test--run-restore) :type 'user-error)
    (should-not (file-exists-p (decklet-db-file)))))

(ert-deftest decklet-test-backup-restore-swaps-files-and-clears-journal ()
  "Restore backs up live data, drops journals, swaps both files, and disconnects."
  (decklet-test--with-temp-db
    (decklet-add-card "live-word")
    (decklet-db--disconnect)
    (let* ((backup-dir (decklet-backup--directory))
           (db-file (decklet-db-file))
           (log-file (decklet-review-log-file))
           (journal-file (concat db-file "-journal"))
           (decklet-backup-prune-max-count 1)
           (connects 0)
           (disconnects 0)
           (decklet-db-pre-connect-hook (list (lambda () (cl-incf connects))))
           (decklet-db-pre-disconnect-hook (list (lambda () (cl-incf disconnects)))))
      (decklet-backup-test--seed-pair backup-dir "backup-payload" "log-payload")
      (decklet-test--touch journal-file "stale-journal")
      (decklet-backup-test--run-restore)
      (should (= connects 1))
      (should (= disconnects 1))
      (should-not decklet-db--conn)
      (should-not (file-exists-p journal-file))
      (should (= 2 (length (decklet-backup--files))))
      (should (string= (decklet-test--file-string db-file) "backup-payload"))
      (should (string= (decklet-test--file-string log-file) "log-payload")))))

(ert-deftest decklet-test-backup-restore-failure-keeps-current-files ()
  "If the review log cannot be restored, the database is not restored either."
  (decklet-test--with-temp-db
    (let ((db-backup (expand-file-name "db-backup" tmp-dir))
          (db-file (decklet-db-file))
          (log-file (decklet-review-log-file)))
      (decklet-test--touch db-file "current-db")
      (decklet-test--touch log-file "current-log")
      (decklet-test--touch db-backup "backup-db")
      (should-error (decklet-backup--replace-db-and-log
                     db-backup (expand-file-name "no-such-log" tmp-dir))
                    :type 'file-missing)
      (should (string= "current-db" (decklet-test--file-string db-file)))
      (should (string= "current-log"
                       (decklet-test--file-string log-file))))))

(ert-deftest decklet-test-backup-restore-distinguishes-same-mtime-backups ()
  "Backups with identical file mtimes stay distinct and individually restorable."
  (decklet-test--with-temp-db
    (let ((backup-dir (decklet-backup--directory))
          seen-choices)
      (decklet-backup-test--seed-pair
       backup-dir "older-db" "older-log" "20260101T010101Z")
      (decklet-backup-test--seed-pair
       backup-dir "newer-db" "newer-log" "20260101T020202Z")
      (cl-letf (((symbol-function 'decklet-backup--read-choice)
                 (lambda (choices _default)
                   (setq seen-choices choices)
                   (caadr choices)))
                ((symbol-function 'yes-or-no-p) (lambda (_p) t)))
        (decklet-db-restore))
      (should (= 2 (length seen-choices)))
      (should-not (equal (caar seen-choices) (caadr seen-choices)))
      (should (string= "older-db" (decklet-test--file-string (decklet-db-file))))
      (should (string= "older-log"
                       (decklet-test--file-string (decklet-review-log-file)))))))

(provide 'decklet-backup-test)
;;; decklet-backup-test.el ends here
