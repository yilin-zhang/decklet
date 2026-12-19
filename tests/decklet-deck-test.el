;;; decklet-deck-test.el --- Tests for decklet-deck.el -*- lexical-binding: t; -*-

;;; Code:

(require 'decklet-test-helpers)

;;; Field setters

(ert-deftest decklet-test-deck-field-setters-fire-hook-only-on-change ()
  "Hint/back setters notify only for normalized value changes."
  (decklet-test--with-temp-db
    (let ((id (plist-get (decklet-add-card "glow") :card-id))
          (events nil))
      (let ((decklet-cards-field-updated-functions
             (list (lambda (evs) (setq events (append events evs))))))
        (should (decklet-set-card-hint id "old hint"))
        (should-not (decklet-set-card-hint id " old hint "))
        (should (decklet-set-card-back id "old back"))
        (should-not (decklet-set-card-back id "old back")))
      (should (equal (mapcar (lambda (e) (plist-get e :field)) events) '(hint back))))))

(ert-deftest decklet-test-deck-prompt-set-word-rejects-missing-card ()
  "Prompting to rename a missing card signals `user-error' before prompting."
  (decklet-test--with-temp-db
    (cl-letf (((symbol-function 'read-string)
               (lambda (&rest _) (error "Should not prompt for missing card"))))
      (should-error (decklet-prompt-set-word 999999) :type 'user-error))))

;;; Card identity

(ert-deftest decklet-test-deck-add-card-refresh-preserves-id ()
  "Re-adding an existing new card refreshes it in place with the same id.
Re-adding an already reviewed card leaves it unchanged."
  (decklet-test--with-temp-db
    (let* ((decklet-add-and-refresh t)
           (old-ts "20250101T000000Z")
           (new-id (decklet-test--add-card-meta
                    "alpha" :last-review nil :timestamp old-ts))
           (reviewed-id (decklet-test--add-card-meta
                         "beta" :state :review :timestamp old-ts)))
      (let ((refreshed (decklet-add-card "alpha")))
        (should (eq 'refreshed (plist-get refreshed :status)))
        (should (= new-id (plist-get refreshed :card-id)))
        (should-not (equal old-ts
                           (decklet-card-meta-added-date
                            (decklet-get-card-meta new-id)))))
      (let ((existing (decklet-add-card "beta")))
        (should (eq 'exists (plist-get existing :status)))
        (should (equal old-ts
                       (decklet-card-meta-due
                        (decklet-get-card-meta reviewed-id))))))))

(ert-deftest decklet-test-deck-mint-card-id-never-reuses-ids ()
  "New card ids stay above the existing max and never reuse a deleted id."
  (decklet-test--with-temp-db
    (let ((seeded-id (+ (truncate (* (float-time) 1e6)) 1000000000000)))
      (decklet-with-db
        (decklet-db--insert-card
         "seeded" (decklet-test--make-card-meta :card-id seeded-id))
        (let ((next-id (plist-get (decklet-add-card "second") :card-id)))
          (should (> next-id seeded-id))))))
  (decklet-test--with-temp-db
    (let ((first (plist-get (decklet-add-card "beta") :card-id)))
      (decklet-delete-card first)
      (decklet-db--disconnect)
      (let ((second (plist-get (decklet-add-card "beta") :card-id)))
        (should-not (= first second))))))

;;; Rating commit

(ert-deftest decklet-test-deck-rating-survives-failure-after-db-write ()
  "A failure after the DB write leaves the rating standing in the log.
Only a failed DB write retires the freshly written log record."
  (decklet-test--with-temp-db
    (decklet-add-card "w")
    (let ((id (decklet-test--card-id "w")))
      (cl-letf (((symbol-function 'decklet-fire-one-card-event)
                 (lambda (&rest _) (error "Hook dispatch failed"))))
        (should-error (decklet-rate-card id 3)))
      (should (decklet-card-meta-last-review (decklet-get-card-meta id)))
      (should (equal (list "rated")
                     (mapcar (lambda (r) (plist-get r :kind))
                             (decklet-test--read-log)))))))

(ert-deftest decklet-test-deck-rating-voids-log-when-db-write-fails ()
  "A failed DB write retires the log record written for the rating."
  (decklet-test--with-temp-db
    (decklet-add-card "w")
    (let ((id (decklet-test--card-id "w")))
      (cl-letf (((symbol-function 'decklet-db--update-card-meta)
                 (lambda (&rest _) (error "Disk full"))))
        (should-error (decklet-rate-card id 3)))
      (should-not (decklet-card-meta-last-review (decklet-get-card-meta id)))
      (should (equal (list "rated"
                           "void")
                     (mapcar (lambda (r) (plist-get r :kind))
                             (decklet-test--read-log)))))))

;;; Tags

(ert-deftest decklet-test-deck-tags-normalize-and-validate ()
  "Tags are stored sorted without duplicates; invalid tags are rejected."
  (decklet-test--with-temp-db
    (let ((id (plist-get (decklet-add-card "rose") :card-id)))
      (decklet-set-card-tags id '("botany"))
      (should (equal (decklet-add-card-tags id '("flower" "botany"))
                     '("botany" "flower")))
      (decklet-remove-card-tags id '("flower"))
      (should (equal (decklet-list-tags) '("botany")))
      (should-error (decklet-set-card-tags id '("bad tag")) :type 'user-error)
      (should (equal (decklet-get-card-tags id) '("botany"))))))

;;; Context word resolution

(ert-deftest decklet-test-deck-prompt-word-uses-context-card-id-function ()
  "Context card providers resolve words or fall back to minibuffer input."
  (decklet-test--with-temp-db
    (let ((id (plist-get (decklet-add-card "amber") :card-id)))
      ;; Custom buffer setting `decklet-context-card-id-function'.
      (decklet-db--disconnect)
      (with-temp-buffer
        (setq-local decklet-context-card-id-function (lambda () id))
        (should (equal "amber" (decklet-prompt-word)))
        (should-not (decklet-session-active-p))
        ;; Non-blank active region wins; whitespace-only region falls through.
        (let ((transient-mark-mode t))
          (insert "  topaz  ")
          (set-mark 1)
          (goto-char (point-max))
          (should (equal "topaz" (decklet-prompt-word)))
          (set-mark 1)
          (goto-char 3)
          (should (equal "amber" (decklet-prompt-word))))
        (deactivate-mark)
        (setq-local decklet-context-card-id-function (lambda () nil))
        (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "  quartz ")))
          (should (equal "quartz" (decklet-prompt-word))))
        (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "   ")))
          (should-error (decklet-prompt-word) :type 'user-error)))
      ;; `decklet-review-mode' resolves `decklet-current-card-id'.
      (let ((buf (get-buffer-create "*decklet-review-context-test*")))
        (unwind-protect
            (with-current-buffer buf
              (decklet-review-mode)
              (let ((decklet-current-card-id id))
                (should (equal "amber" (decklet-prompt-word))))
              (let ((decklet-current-card-id nil))
                (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "onyx")))
                  (should (equal "onyx" (decklet-prompt-word))))))
          (decklet-test--force-kill buf)))
      ;; `decklet-edit-mode' resolves the card at point.
      (let ((buf (get-buffer-create "*decklet-edit-context-test*")))
        (unwind-protect
            (with-current-buffer buf
              (decklet-edit-mode)
              (decklet-edit-refresh)
              (decklet-edit--goto-card-id id)
              (should (equal "amber" (decklet-prompt-word)))
              (goto-char (point-max))
              (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "opal")))
                (should (equal "opal" (decklet-prompt-word)))))
          (decklet-test--force-kill buf))))))

(provide 'decklet-deck-test)
;;; decklet-deck-test.el ends here
