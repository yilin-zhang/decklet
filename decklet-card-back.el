;;; decklet-card-back.el --- Card back popup for Decklet -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Yilin Zhang

;;; Commentary:

;; Popup buffer for viewing and editing a card's back.  Saving the
;; buffer writes the card back to the database, and killing a modified
;; buffer prompts first.

;;; Code:

(require 'seq)

(require 'decklet-core)
(require 'decklet-db)
(require 'decklet-deck)

(defcustom decklet-card-back-buffer-major-mode 'org-mode
  "Major mode used for the card back popup buffer."
  :type 'function
  :group 'decklet)

(defvar-local decklet-card-back--card-id nil
  "Card id associated with the current card back buffer.")
(put 'decklet-card-back--card-id 'permanent-local t)

(defun decklet-save-card-back ()
  "Save the card back content to db and return non-nil."
  (interactive nil decklet-card-back-mode)
  (let ((card-id decklet-card-back--card-id)
        (content (save-restriction
                   (widen)
                   (buffer-substring-no-properties (point-min) (point-max)))))
    (decklet-with-db
      (decklet-set-card-back card-id content)
      (set-buffer-modified-p nil)
      ;; Non-file buffers have a constant 0 modtime, so invalidate prior
      ;; `(t . TIME)' undo markers or undoing past save clears modified-p.
      (when (consp buffer-undo-list)
        (dolist (entry buffer-undo-list)
          (when (eq (car-safe entry) t)
            (setcdr entry -1))))
      (message "Wrote card back of word \"%s\""
               (decklet-get-card-word card-id))
      t)))
(put 'decklet-save-card-back 'permanent-local-hook t)

(defun decklet-card-back--kill-buffer-query ()
  "`kill-buffer-query-functions' handler for `decklet-card-back-mode'.
Offer to save a modified buffer, and return nil if the user cancels."
  (if (not (buffer-modified-p))
      t
    (if decklet-card-back--card-id
        (pcase (read-char-choice
                (format "Card back \"%s\" modified; (s)ave, (d)iscard, or (c)ancel? "
                        (buffer-name))
                '(?s ?d ?c))
          (?s (decklet-save-card-back) t)
          (?d (set-buffer-modified-p nil) t)
          (?c nil))
      (pcase (read-char-choice
              (format "Deleted card back \"%s\" modified; (d)iscard or (c)ancel? "
                      (buffer-name))
              '(?d ?c))
        (?d (set-buffer-modified-p nil) t)
        (?c nil)))))
(put 'decklet-card-back--kill-buffer-query 'permanent-local-hook t)

(define-minor-mode decklet-card-back-mode
  "Minor mode for editing a Decklet card back in a popup."
  :interactive nil
  :lighter " Decklet-Back"
  (if decklet-card-back-mode
      (progn
        (setq-local buffer-offer-save 'always)
        (add-hook 'write-contents-functions #'decklet-save-card-back nil t)
        (add-hook 'kill-buffer-query-functions
                  #'decklet-card-back--kill-buffer-query nil t))
    (kill-local-variable 'buffer-offer-save)
    (remove-hook 'write-contents-functions #'decklet-save-card-back t)
    (remove-hook 'kill-buffer-query-functions
                 #'decklet-card-back--kill-buffer-query t)))
(put 'decklet-card-back-mode 'permanent-local t)

(defun decklet-card-back-release (&optional allow-modified)
  "Close unmodified card back popups.
Unless ALLOW-MODIFIED is non-nil, signal a `user-error' if any
popup has unsaved edits."
  (let ((popups (seq-filter (lambda (buffer)
                              (buffer-local-value 'decklet-card-back-mode buffer))
                            (buffer-list))))
    (unless allow-modified
      (when (seq-some #'buffer-modified-p popups)
        (user-error "Save or discard the modified card backs first")))
    (dolist (buffer popups)
      (unless (buffer-modified-p buffer)
        (kill-buffer buffer)))))

(defun decklet-card-back--buffer-name (word)
  "Return the card back popup buffer name for WORD."
  (format "*Decklet Card Back: %s*" word))

(defun decklet-card-back--find-buffer (card-id)
  "Return the live card back popup buffer for CARD-ID, or nil."
  (seq-find (lambda (buffer)
              (eql (buffer-local-value 'decklet-card-back--card-id buffer)
                   card-id))
            (buffer-list)))

(defun decklet-card-back--on-cards-renamed (events)
  "Rename open card back popups whose cards were renamed in EVENTS."
  (dolist (event events)
    (let ((buffer (decklet-card-back--find-buffer (plist-get event :card-id))))
      (when buffer
        (with-current-buffer buffer
          (rename-buffer
           (decklet-card-back--buffer-name (plist-get event :new-word))
           t))))))

(defun decklet-card-back--on-cards-deleted (events)
  "Close unmodified popups for deleted cards in EVENTS, or detach modified ones."
  (dolist (event events)
    (when-let* ((buffer (decklet-card-back--find-buffer (plist-get event :card-id))))
      (if (buffer-modified-p buffer)
          (with-current-buffer buffer
            (setq decklet-card-back--card-id nil)
            ;; Detach DB saving so `C-x C-s' can write to a file and
            ;; `save-some-buffers' does not fail on this buffer.
            (kill-local-variable 'buffer-offer-save)
            (remove-hook 'write-contents-functions #'decklet-save-card-back t)
            (rename-buffer
             (decklet-card-back--buffer-name
              (concat (plist-get (plist-get event :card) :word) " [deleted]"))
             t))
        (kill-buffer buffer)))))

(add-hook 'decklet-cards-renamed-functions #'decklet-card-back--on-cards-renamed)
(add-hook 'decklet-cards-deleted-functions #'decklet-card-back--on-cards-deleted)

(defun decklet-show-card-back (word)
  "Open the card back popup buffer for WORD."
  (interactive (list (decklet-prompt-word "Word: ")))
  (let* ((card (decklet-with-db
                 (or (decklet-db--select-card-row-by-word word)
                     (user-error "No card found for \"%s\"" word))))
         (card-id (plist-get card :card-id))
         (back (plist-get card :back))
         (name (decklet-card-back--buffer-name word))
         (existing (get-buffer name))
         (buffer (or (decklet-card-back--find-buffer card-id)
                     (if (and existing (buffer-modified-p existing))
                         (generate-new-buffer name)
                       (get-buffer-create name)))))
    ;; Keep unsaved edits in the popup and show them as is.
    (unless (and (buffer-modified-p buffer)
                 (eql (buffer-local-value 'decklet-card-back--card-id buffer)
                      card-id))
      (decklet-card-back--load buffer card-id back))
    (pop-to-buffer buffer)))

(defun decklet-card-back--load (buffer card-id back)
  "Fill BUFFER with CARD-ID's card BACK and enable the popup mode."
  (with-current-buffer buffer
    (let ((inhibit-read-only t))
      (erase-buffer)
      (funcall decklet-card-back-buffer-major-mode)
      (setq-local decklet-card-back--card-id card-id)
      (when back
        (insert back))
      (goto-char (point-min)))
    ;; An existing back opens read-only.
    (setq buffer-read-only (and back t))
    ;; Loading is not an edit, so killing or undoing must not treat it as one.
    (set-buffer-modified-p nil)
    (setq buffer-undo-list nil)
    (decklet-card-back-mode 1)))

(provide 'decklet-card-back)
;;; decklet-card-back.el ends here
