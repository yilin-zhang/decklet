;;; decklet-card-back-test.el --- Tests for decklet-card-back.el -*- lexical-binding: t; -*-

;;; Code:

(require 'decklet-test-helpers)

(defun decklet-card-back-test--open (word)
  "Open WORD's card-back popup without touching windows and return its buffer."
  (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
    (decklet-show-card-back word))
  (let ((card-id (decklet-test--card-id word)))
    (seq-find (lambda (buffer)
                (eql card-id (buffer-local-value 'decklet-card-back--card-id buffer)))
              (buffer-list))))

(ert-deftest decklet-test-card-back-kill-asks-before-losing-edits ()
  "Killing a modified card back asks to save, discard, or cancel.
Save writes the edit, discard keeps the stored back, and cancel keeps
the buffer and its edit."
  (pcase-dolist (`(,choice ,alive ,stored) '((?s nil "new-back")
                                             (?d nil "old-back")
                                             (?c t "old-back")))
    (decklet-test--with-temp-db
      (decklet-add-card "bright")
      (decklet-set-card-back (decklet-test--card-id "bright") "old-back")
      (let ((buf (decklet-card-back-test--open "bright")))
        (unwind-protect
            (progn
              (with-current-buffer buf
                (let ((inhibit-read-only t))
                  (erase-buffer)
                  (insert "new-back")))
              (cl-letf (((symbol-function 'read-char-choice) (lambda (&rest _) choice)))
                (kill-buffer buf))
              (should (eq alive (buffer-live-p buf)))
              (when alive (should (buffer-modified-p buf)))
              (should (equal stored (decklet-get-card-back
                                     (decklet-test--card-id "bright")))))
          (decklet-test--force-kill buf))))))

(ert-deftest decklet-test-card-back-reopen-keeps-unsaved-edits ()
  "Reopening a modified card back keeps its unsaved edits, even after rename."
  (decklet-test--with-temp-db
    (let* ((id (plist-get (decklet-add-card "glow") :card-id))
           (buf (decklet-card-back-test--open "glow")))
      (unwind-protect
          (progn
            (with-current-buffer buf (insert "draft"))
            (should (eq buf (decklet-card-back-test--open "glow")))
            (decklet-set-card-word id "gleam")
            (should (eq buf (decklet-card-back-test--open "gleam")))
            (with-current-buffer buf
              (should (buffer-modified-p))
              (should (string= "draft" (buffer-string)))))
        (decklet-test--force-kill buf)))))

(ert-deftest decklet-test-card-back-save-narrowed-and-undo ()
  "Saving while narrowed writes the whole buffer; undoing past save stays modified."
  (decklet-test--with-temp-db
    (let* ((id (plist-get (decklet-add-card "glow") :card-id))
           (buf (decklet-card-back-test--open "glow")))
      (unwind-protect
          (progn
            (with-current-buffer buf
              (insert "line1\nline2")
              (undo-boundary)
              (narrow-to-region (point-min) (+ (point-min) 5))
              (decklet-save-card-back))
            (should (equal "line1\nline2" (decklet-get-card-back id)))
            (with-current-buffer buf
              (widen)
              (undo)
              (should (buffer-modified-p))))
        (decklet-test--force-kill buf)))))

(ert-deftest decklet-test-card-back-delete-detaches-unsaved-draft ()
  "Deleting a card kills clean popups, detaches modified drafts from future saves."
  (decklet-test--with-temp-db
    (let* ((id (plist-get (decklet-add-card "glow") :card-id))
           (clean-id (plist-get (decklet-add-card "clean") :card-id))
           (buf (decklet-card-back-test--open "glow"))
           (clean-buf (decklet-card-back-test--open "clean"))
           (reopened nil))
      (unwind-protect
          (progn
            (with-current-buffer buf
              (insert "draft"))
            (decklet-delete-card clean-id)
            (should-not (buffer-live-p clean-buf))
            (decklet-delete-card id)
            (should (buffer-live-p buf))
            (let ((new-id (plist-get (decklet-add-card "glow") :card-id)))
              (setq reopened (decklet-card-back-test--open "glow"))
              (should-not (eq reopened buf))
              ;; Detached drafts are skipped by `save-some-buffers' and do not
              ;; write over a newly added card with the same word.
              (save-some-buffers t)
              (should-not (decklet-get-card-back new-id))
              (with-current-buffer buf
                (should (string= "draft" (buffer-string))))))
        (decklet-test--force-kill buf)
        (decklet-test--force-kill clean-buf)
        (decklet-test--force-kill reopened)))))

(ert-deftest decklet-test-card-back-save-outside-session-closes-connection ()
  "Saving a card back with no review or edit open writes it and disconnects.
The save opens the connection itself, so it must not leave it open."
  (decklet-test--with-temp-db
    (decklet-add-card "calm")
    (let ((buf (decklet-card-back-test--open "calm")))
      (decklet-db--disconnect)
      (unwind-protect
          (progn
            (with-current-buffer buf
              (insert "quiet")
              (decklet-save-card-back))
            (should-not decklet-db--conn)
            (should (equal "quiet" (decklet-get-card-back
                                    (decklet-test--card-id "calm")))))
        (decklet-test--force-kill buf)))))

(provide 'decklet-card-back-test)
;;; decklet-card-back-test.el ends here
