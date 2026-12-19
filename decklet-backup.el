;;; decklet-backup.el --- Backup and restore for Decklet -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Yilin Zhang

;;; Commentary:

;; Paired database and review-log backup, pruning, and restore support.

;;; Code:

(require 'parse-time)
(require 'seq)

(require 'decklet-core)
(require 'decklet-db)
(require 'decklet-review-log)

;; Backups

(defgroup decklet-backup nil
  "Database backups for Decklet."
  :group 'decklet)

(defcustom decklet-backup-directory "backups"
  "Directory for Decklet database backups.
A relative name is resolved against `decklet-directory'."
  :type 'directory
  :group 'decklet-backup)

(defcustom decklet-backup-automatic t
  "Whether to back up the database when Decklet sessions start and end.
Set to nil to back up only by hand."
  :type 'boolean
  :group 'decklet-backup)

(defcustom decklet-backup-prune-max-count 20
  "Maximum number of backups to retain.
When the count exceeds this, oldest backups are deleted silently.
Set to nil to disable pruning."
  :type '(choice (const :tag "Disabled" nil) integer)
  :group 'decklet-backup)

(defun decklet-backup--file-pattern (base ext)
  "Return a regexp matching timestamped backup files for BASE.EXT."
  (format "\\`%s-\\([0-9]\\{8\\}T[0-9]\\{6\\}Z\\)\\.%s\\'"
          (regexp-quote base)
          (regexp-quote ext)))

(defun decklet-backup--timestamp ()
  "Return the current time as a UTC timestamp for filenames."
  (format-time-string "%Y%m%dT%H%M%SZ" nil "UTC0"))

(defun decklet-backup--file-name (base ext timestamp)
  "Return the backup file name for BASE.EXT at TIMESTAMP."
  (format "%s-%s.%s" base timestamp ext))

(defun decklet-backup--directory ()
  "Return the resolved backup directory path."
  (file-name-as-directory
   (expand-file-name decklet-backup-directory decklet-directory)))

(defun decklet-backup--write-pair ()
  "Create a paired database/review-log backup and prune old backup pairs.
A second backup within the same second overwrites the first, since both
are snapshots of the same state."
  (let* ((backup-dir (decklet-backup--directory))
         (db-file (decklet-db-file))
         (log-file (decklet-review-log-file))
         (base (file-name-base db-file))
         (timestamp (decklet-backup--timestamp))
         (db-backup (expand-file-name
                     (decklet-backup--file-name base "sqlite" timestamp)
                     backup-dir))
         (log-backup (expand-file-name
                      (decklet-backup--file-name
                       (file-name-base log-file)
                       (file-name-extension log-file)
                       timestamp)
                      backup-dir))
         (created-files nil))
    (make-directory backup-dir t)
    (condition-case err
        (progn
          ;; On error, delete only the files this attempt created, never
          ;; an existing backup it was overwriting.
          (unless (file-exists-p db-backup)
            (push db-backup created-files))
          ;; Copying the live database file is safe because `decklet-db.el'
          ;; uses TRUNCATE journal mode and Emacs runs single-threaded.
          (copy-file db-file db-backup t t t)
          (unless (file-exists-p log-backup)
            (push log-backup created-files))
          (if (file-exists-p log-file)
              (copy-file log-file log-backup t t t)
            (let ((coding-system-for-write 'utf-8-unix))
              (with-temp-file log-backup))))
      (error
       (dolist (file created-files)
         (delete-file file))
       (signal (car err) (cdr err))))
    (decklet-backup--prune-pairs)))

(defun decklet-backup--file-timestamp (db-backup)
  "Return the UTC timestamp string embedded in DB-BACKUP's filename, or nil."
  (when db-backup
    (let ((name (file-name-nondirectory db-backup))
          (pattern (decklet-backup--file-pattern
                    (file-name-base (decklet-db-file)) "sqlite")))
      (when (string-match pattern name)
        (match-string 1 name)))))

(defun decklet-backup--matching-log-file (db-backup)
  "Return the review-log backup paired with DB-BACKUP, or nil."
  (when-let* ((timestamp (decklet-backup--file-timestamp db-backup))
              (log-file (decklet-review-log-file))
              (candidate (expand-file-name
                          (decklet-backup--file-name
                           (file-name-base log-file)
                           (file-name-extension log-file)
                           timestamp)
                          (decklet-backup--directory))))
    (and (file-exists-p candidate) candidate)))

(defun decklet-backup--prune-pairs ()
  "Prune old database backups and their matching review-log backups."
  (when (and decklet-backup-prune-max-count
             (> decklet-backup-prune-max-count 0))
    (dolist (db-backup
             (nthcdr decklet-backup-prune-max-count
                     (decklet-backup--files)))
      (let ((log-backup (decklet-backup--matching-log-file db-backup)))
        (condition-case err
            (progn
              (when log-backup
                (delete-file log-backup))
              (delete-file db-backup))
          (error
           (message "Decklet: backup pair prune failed for %s: %s"
                    (abbreviate-file-name db-backup)
                    (error-message-string err))))))))

(defun decklet-backup--temp-file-beside (file)
  "Create an empty temporary file in FILE's directory and return its name."
  (let ((dir (file-name-directory (expand-file-name file))))
    (make-directory dir t)
    (make-temp-file (expand-file-name ".decklet-restore-" dir))))

(defun decklet-backup--replace-db-and-log (db-backup log-backup)
  "Replace the database and review log with DB-BACKUP and LOG-BACKUP.
If either copy fails, neither file is changed."
  (let* ((db-target (file-truename (decklet-db-file)))
         (log-target (file-truename (decklet-review-log-file)))
         (db-tmp (decklet-backup--temp-file-beside db-target))
         (log-tmp (decklet-backup--temp-file-beside log-target)))
    (unwind-protect
        (progn
          ;; Keeping the mtime lets `decklet-db-backup' skip backing up
          ;; a database that was just restored.
          (copy-file db-backup db-tmp 'overwrite 'keep-time)
          (copy-file log-backup log-tmp 'overwrite 'keep-time)
          (rename-file db-tmp db-target 'overwrite)
          ;; Drop stale journal/WAL sidecars from the replaced DB so
          ;; SQLite does not roll them back onto the restored file.
          (dolist (suffix '("-journal" "-wal" "-shm"))
            (delete-file (concat db-target suffix)))
          (rename-file log-tmp log-target 'overwrite))
      (delete-file db-tmp)
      (delete-file log-tmp))))

(defun decklet-backup--files ()
  "Return backup files sorted by newest first.
Filenames embed a UTC timestamp, so lexicographic order is
chronological order."
  (let ((backup-dir (decklet-backup--directory))
        (pattern (decklet-backup--file-pattern
                  (file-name-base (decklet-db-file)) "sqlite")))
    (when (file-directory-p backup-dir)
      (sort (directory-files backup-dir t pattern) #'string>))))

(defun decklet-backup--choice-label (db-backup)
  "Return a unique local-time label for DB-BACKUP from its filename timestamp."
  (format-time-string
   "%Y-%m-%d %H:%M:%S %z"
   (parse-iso8601-time-string (decklet-backup--file-timestamp db-backup))))

(defun decklet-backup--read-choice (choices default-choice)
  "Read a backup from CHOICES with DEFAULT-CHOICE, keeping newest-first order."
  (let ((table (lambda (string pred action)
                 (if (eq action 'metadata)
                     '(metadata (display-sort-function . identity)
                                (cycle-sort-function . identity))
                   (complete-with-action action choices string pred)))))
    (completing-read "Restore backup: " table nil t nil nil default-choice)))

(defun decklet-db-backup ()
  "Create a database backup if the DB has changed since the last backup."
  (interactive)
  (let ((db-file (decklet-db-file)))
    (if (not (file-exists-p db-file))
        (when (called-interactively-p 'any)
          (message "No database file found; skipping backup"))
      (let* ((attrs (file-attributes (file-truename db-file)))
             (mtime (file-attribute-modification-time attrs))
             (latest-backup (car (decklet-backup--files)))
             (latest-mtime (when latest-backup
                             (file-attribute-modification-time
                              (file-attributes (file-truename latest-backup))))))
        (if (and (equal mtime latest-mtime)
                 (decklet-backup--matching-log-file latest-backup))
            (when (called-interactively-p 'any)
              (message "Backup not needed; database unchanged"))
          (decklet-backup--write-pair)
          (when (called-interactively-p 'any)
            (message "Backup created")))))))

(defun decklet-backup-session ()
  "Back up the database when `decklet-backup-automatic' is non-nil.
Meant for session start and quit hooks."
  (when decklet-backup-automatic
    (condition-case err
        (decklet-db-backup)
      (error
       (display-warning
        'decklet
        (format "Automatic backup failed: %s" (error-message-string err))
        :error)))))

(defun decklet-db-restore ()
  "Restore the database from a selected backup file."
  (interactive)
  (when (decklet-db--session-buffers)
    (user-error
     "Please disconnect Decklet before restore; use `decklet-disconnect'"))
  (let* ((files (seq-filter #'decklet-backup--matching-log-file
                            (decklet-backup--files)))
         (db-file (decklet-db-file)))
    (unless files
      (user-error "No backups found in %s" (decklet-backup--directory)))
    (let* ((choices (mapcar (lambda (file)
                              (cons (decklet-backup--choice-label file) file))
                            files))
           (default-choice (caar choices))
           (selection (decklet-backup--read-choice choices default-choice))
           (db-backup (cdr (assoc selection choices)))
           (log-backup (decklet-backup--matching-log-file db-backup)))
      (when (yes-or-no-p (format "Restore %s to %s? "
                                 (file-name-nondirectory db-backup)
                                 db-file))
        ;; Release the file before replacing it.
        (decklet-db--disconnect)
        (run-hooks 'decklet-db-pre-connect-hook)
        (unwind-protect
            (progn
              ;; Back up the current DB before overwriting it, skipping
              ;; pruning so the chosen backup cannot be deleted, and
              ;; skipping if a same-second write would overwrite it.
              (unless (equal (file-name-nondirectory db-backup)
                             (decklet-backup--file-name
                              (file-name-base db-file)
                              "sqlite"
                              (decklet-backup--timestamp)))
                (let ((decklet-backup-prune-max-count nil))
                  (decklet-db-backup)))
              (decklet-backup--replace-db-and-log db-backup log-backup))
          (decklet-run-hook-isolated 'decklet-db-pre-disconnect-hook))
        (message "Restored database and review log from %s"
                 (file-name-nondirectory db-backup))))))


(provide 'decklet-backup)
;;; decklet-backup.el ends here
