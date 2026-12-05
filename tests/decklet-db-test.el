;;; decklet-db-test.el --- Tests for decklet-db.el -*- lexical-binding: t; -*-

;;; Code:

(require 'decklet-test-helpers)

;;; Card identity and fields

(ert-deftest decklet-test-db-scheduling-writes-keep-user-fields ()
  "Rating and renaming a card leave its hint, back and tags alone."
  (decklet-test--with-temp-db
    (decklet--add-card "lucid")
    (let ((id (decklet-test--card-id "lucid")))
      (decklet-set-card-hint id "adj.")
      (decklet-set-card-back id "clear and bright")
      (decklet-set-card-tags id '("reading"))
      (decklet-rate-card id 3)
      (decklet-set-card-word id "lucidity")
      (should (equal "adj." (decklet-get-card-hint id)))
      (should (equal "clear and bright" (decklet-get-card-back id)))
      (should (equal '("reading") (decklet-get-card-tags id))))))

;;; Connection lifecycle

(ert-deftest decklet-test-db-connection-lives-while-a-session-buffer-does ()
  "The connection stays open until the last session buffer is killed.
An open card-back popup does not keep it open."
  (decklet-test--with-temp-db
    (decklet-db--ensure)
    (decklet-test--with-temp-buffers (first second popup)
      (dolist (buf (list first second))
        (with-current-buffer buf (decklet-db--acquire-session-buffer)))
      (with-current-buffer popup (decklet-card-back-mode 1))
      (kill-buffer first)
      (should decklet-db--conn)
      (kill-buffer second)
      (should (buffer-live-p popup))
      (should-not decklet-db--conn))))

(ert-deftest decklet-test-db-disconnect-needs-every-session-buffer-to-die ()
  "`decklet-disconnect' keeps the DB open if a session buffer refuses to die.
Once every buffer can die, it kills them all, closes the DB, and runs
the pre-disconnect hook exactly once."
  (decklet-test--with-temp-db
    (decklet-db--ensure)
    (decklet-test--with-temp-buffers (plain stubborn)
      (dolist (buf (list plain stubborn))
        (with-current-buffer buf (decklet-db--acquire-session-buffer)))
      (with-current-buffer stubborn
        (add-hook 'kill-buffer-query-functions #'ignore nil t))
      (let* ((hook-count 0)
             (decklet-db-pre-disconnect-hook (list (lambda () (cl-incf hook-count)))))
        (should-error (decklet-disconnect) :type 'user-error)
        (should (buffer-live-p stubborn))
        (should decklet-db--conn)
        (should (= hook-count 0))
        (with-current-buffer stubborn
          (remove-hook 'kill-buffer-query-functions #'ignore t))
        (decklet-disconnect)
        (should-not (buffer-live-p plain))
        (should-not (buffer-live-p stubborn))
        (should-not decklet-db--conn)
        (should (= hook-count 1))))))

(ert-deftest decklet-test-db-pre-connect-hook-gates-each-connection ()
  "The pre-connect hook can refuse a connection, and runs once per opening.
A failure after `pre-connect-hook' closes the partial connection and
runs `pre-disconnect-hook' so lock holders clean up."
  (decklet-test--with-temp-db
    (let ((decklet-db-pre-connect-hook (list (lambda () (user-error "Refused")))))
      (should-error (decklet-db--ensure) :type 'user-error)
      (should-not decklet-db--conn)
      (should-not (file-exists-p (decklet-db-file))))
    (let* ((disconnects 0)
           (decklet-db-pre-connect-hook (list #'ignore))
           (decklet-db-pre-disconnect-hook
            (list (lambda () (cl-incf disconnects)))))
      (cl-letf (((symbol-function 'sqlite-execute)
                 (lambda (&rest _) (error "Schema init failed"))))
        (should-error (decklet-db--ensure)))
      (should-not decklet-db--conn)
      (should (= disconnects 1)))
    (let* ((hook-count 0)
           (decklet-db-pre-connect-hook (list (lambda () (cl-incf hook-count)))))
      (decklet-db--ensure)
      (decklet-db--ensure)
      (should (= hook-count 1)))))

(ert-deftest decklet-test-db-with-db-disconnects-when-idle-and-outermost ()
  "`decklet-with-db' closes an idle connection only at the outermost exit.
It keeps the connection open while a session buffer lives, and still
disconnects when the body signals an error."
  (decklet-test--with-temp-db
    ;; Nested calls share one connection and disconnect only once at the end.
    (let* ((disconnects 0)
           (decklet-db-pre-disconnect-hook
            (list (lambda () (cl-incf disconnects)))))
      (decklet-with-db
        (decklet-db--ensure)
        (decklet-with-db
          (should decklet-db--conn))
        (should decklet-db--conn)
        (should (= disconnects 0)))
      (should-not decklet-db--conn)
      (should (= disconnects 1)))
    ;; Errors still release an idle connection.
    (should-error
     (decklet-with-db
       (decklet-db--ensure)
       (error "Boom")))
    (should-not decklet-db--conn)
    ;; A live session buffer keeps the connection open across `decklet-with-db'.
    (decklet-test--with-temp-buffers (session)
      (with-current-buffer session (decklet-db--acquire-session-buffer))
      (decklet-with-db
        (decklet-db--ensure))
      (should (decklet-session-active-p))
      (should decklet-db--conn))
    (should-not (decklet-session-active-p))))

(ert-deftest decklet-test-db-disconnect-resets-card-id-counter ()
  "Disconnecting resets `decklet-db--last-card-id' for the next database."
  (decklet-test--with-temp-db
    (let ((other-dir (expand-file-name "other/" tmp-dir))
          (seeded-id (+ (truncate (* (float-time) 1e6)) 1000000000000)))
      (let ((decklet-directory other-dir))
        (decklet-with-db
          (decklet-db--insert-card
           "seeded" (decklet-test--make-card-meta :card-id seeded-id))))
      ;; Mint an id in the first database, then switch to `other-dir'.
      ;; If disconnect did not clear the counter, minting in `other-dir'
      ;; would stay near wall-clock time and fall below SEEDED-ID.
      (decklet-with-db
        (decklet--add-card "first"))
      (let ((decklet-directory other-dir))
        (decklet-with-db
          (let ((next-id (plist-get (decklet--add-card "second") :card-id)))
            (should (> next-id seeded-id))))))))

;;; Due queries

(ert-deftest decklet-test-db-due-items-follow-review-day-boundaries ()
  "Interday learning cards come due by review day; intraday ones by minute.
On a 25-hour DST fall-back day, a review card graded today is not due again."
  (decklet-test--with-temp-db
    (let ((old-tz (getenv "TZ"))
          (decklet-day-rollover-hour 4))
      (unwind-protect
          (progn
            (setenv "TZ" "America/Los_Angeles")
            ;; 2026-10-31 04:30 PDT: inside a 25-hour fall-back review day
            ;; ending 2026-11-01 04:00 PST (12:00Z).
            (let* ((now (date-to-time "2026-10-31T04:30:00-07:00"))
                   (yesterday (date-to-time "2026-10-30T21:00:00-07:00"))
                   (interday-due (date-to-time "2026-10-31T21:00:00-07:00"))
                   (intraday-due (date-to-time "2026-10-31T04:40:00-07:00"))
                   (fallback-due (date-to-time "2026-11-01T03:30:00-08:00")))
              (decklet-test--add-card-meta
               "interday-learn" :state :learning :step 1
               :added-date (decklet-test--ts yesterday)
               :last-review (decklet-test--ts yesterday)
               :due (decklet-test--ts interday-due))
              (decklet-test--add-card-meta
               "intraday-learn" :state :learning :step 0
               :added-date (decklet-test--ts now)
               :last-review (decklet-test--ts now)
               :due (decklet-test--ts intraday-due))
              (decklet-test--add-card-meta
               "graded-today" :state :review
               :added-date (decklet-test--ts yesterday)
               :last-review (decklet-test--ts now)
               :due (decklet-test--ts fallback-due))
              (should (equal '("interday-learn")
                             (mapcar (lambda (c) (plist-get c :word))
                                     (decklet-db--due-items now))))
              (should (equal (decklet-test--ts intraday-due)
                             (decklet-db--next-due-time now)))))
        (setenv "TZ" old-tz)))))

(provide 'decklet-db-test)
;;; decklet-db-test.el ends here
