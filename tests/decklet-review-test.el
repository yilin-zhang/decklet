;;; decklet-review-test.el --- Tests for decklet-review.el -*- lexical-binding: t; -*-

;;; Code:

(require 'decklet-test-helpers)

(defmacro decklet-test-review--in-session (&rest body)
  "Run BODY in a live review buffer, killing it on exit."
  (declare (indent 0) (debug t))
  `(let ((buf (get-buffer-create decklet-review-buffer-name)))
     (unwind-protect
         (with-current-buffer buf
           (decklet-review-mode)
           ,@body)
       (decklet-test--force-kill buf))))

;;; Grading

(ert-deftest decklet-test-review-daily-goal-hook-fires-once ()
  "The daily-goal hook fires once, on the rating that reaches the goal."
  (decklet-test--with-temp-db
    (decklet-add-card "first")
    (decklet-add-card "second")
    (let* ((decklet-review-daily-goal 1)
           (hook-count 0)
           (decklet-review-daily-goal-reached-hook
            (list (lambda () (cl-incf hook-count)))))
      (decklet-review--refresh-counter)
      (cl-letf (((symbol-function 'decklet-review--advance) #'ignore))
        (dolist (word '("first" "second"))
          (setq decklet-current-card-id (decklet-test--card-id word))
          (decklet-review--handle-grade 3)))
      (should (= hook-count 1)))))

;;; Undo

(ert-deftest decklet-test-review-undo-walks-back-and-confirm-walks-forward ()
  "Undo revisits earlier cards newest first without touching the DB.
Confirming the undone cards walks forward again, and review then
resumes with the card that was showing before the undo."
  (decklet-test--with-temp-db
    (dolist (word '("a" "b" "c")) (decklet-add-card word))
    (let ((a (decklet-test--card-id "a"))
          (b (decklet-test--card-id "b"))
          (c (decklet-test--card-id "c")))
      (decklet-test-review--in-session
        (setq decklet-current-card-id a
              decklet-review--due-card-ids (list b c))
        (decklet-review--handle-grade 3)
        (decklet-review--handle-grade 3)
        (should (eql c decklet-current-card-id))
        (let ((rated-a (decklet-get-card-meta a)))
          (decklet-review-undo)
          (should (eql b decklet-current-card-id))
          (decklet-review-undo)
          (should (eql a decklet-current-card-id))
          (should (equal rated-a (decklet-get-card-meta a))))
        (decklet-review-next-card)
        (should (eql b decklet-current-card-id))
        (decklet-review-next-card)
        (should (eql c decklet-current-card-id))
        (should (= 2 (length (decklet-test--read-log))))))))

(ert-deftest decklet-test-review-undo-skips-deleted-cards ()
  "Undo passes over a card deleted after it was reviewed."
  (decklet-test--with-temp-db
    (dolist (word '("a" "b" "c")) (decklet-add-card word))
    (let ((a (decklet-test--card-id "a"))
          (b (decklet-test--card-id "b"))
          (c (decklet-test--card-id "c")))
      (decklet-test-review--in-session
        (setq decklet-current-card-id a
              decklet-review--due-card-ids (list b c))
        (decklet-review--handle-grade 3)
        (decklet-review--handle-grade 3)
        (decklet-delete-card b)
        (decklet-review-undo)
        (should (eql a decklet-current-card-id))
        (decklet-review-next-card)
        (should (eql c decklet-current-card-id))))))

(ert-deftest decklet-test-review-rerate-recomputes-and-retires-later-entries ()
  "Re-rating after undo starts from pre-meta and retires later reviews of that card.
Void records are written after the replacement rating so an interrupted
write still leaves the replacement on disk."
  (decklet-test--with-temp-db
    (dolist (word '("a" "b" "c")) (decklet-add-card word))
    (let ((a (decklet-test--card-id "a"))
          (b (decklet-test--card-id "b"))
          (c (decklet-test--card-id "c")))
      (decklet-test-review--in-session
        (setq decklet-current-card-id a
              decklet-review--due-card-ids (list b c))
        (decklet-review--handle-grade 1)
        ;; Simulate A becoming due again after B is reviewed, with C still
        ;; pending so the session stays open for undo.
        (setq decklet-review--due-card-ids (list a c))
        (decklet-review--handle-grade 3)
        (should (eql a decklet-current-card-id))
        (decklet-review--handle-grade 3)
        (should (eql c decklet-current-card-id))
        (dotimes (_ 3) (decklet-review-undo))
        (should (eql a decklet-current-card-id))
        (decklet-review--handle-grade 4)
        ;; Re-rating A dropped A's later review; confirming B resumes at C.
        (should (eql b decklet-current-card-id))
        (decklet-review-next-card)
        (should (eql c decklet-current-card-id)))
      (let* ((records (decklet-test--read-log))
             (rated-a (seq-filter (lambda (r) (and (equal (plist-get r :kind) "rated")
                                                   (eql (plist-get r :card_id) a)))
                                  records))
             (voided (mapcar (lambda (r) (plist-get r :voids))
                             (seq-filter (lambda (r) (equal (plist-get r :kind) "void"))
                                         records)))
             (effective (seq-remove (lambda (r) (memql (plist-get r :id) voided))
                                    rated-a)))
        ;; Both original ratings of A are voided; the replacement stands alone,
        ;; starts from a new-card state, matches the DB, and precedes its voids.
        (should (equal '(4) (mapcar (lambda (r) (plist-get r :grade)) effective)))
        (should (null (plist-get (car effective) :pre_stability)))
        (should (= (plist-get (car effective) :post_stability)
                   (decklet-card-meta-stability (decklet-get-card-meta a))))
        (should (equal '("rated" "rated" "rated" "rated" "void" "void")
                       (mapcar (lambda (r) (plist-get r :kind)) records)))))))

(ert-deftest decklet-test-review-undo-renders-from-pre-rating-meta ()
  "While undoing, the review buffer renders the card's pre-rating meta.
Re-rating applies the new grade to the trail entry's `:pre-meta', so the
predicted intervals must come from that state too."
  (decklet-test--with-temp-db
    (let* ((id (plist-get (decklet-add-card "lucid") :card-id))
           ;; A second due card keeps the session open after the grade.
           (other (plist-get (decklet-add-card "vivid") :card-id))
           (seen nil))
      (decklet-test-review--in-session
        (setq decklet-current-card-id id
              decklet-review--due-card-ids (list other))
        (cl-letf (((symbol-function 'decklet-review-component-rates)
                   (lambda ()
                     (push (cons decklet-current-card-id
                                 (decklet-card-meta-effective-state
                                  (plist-get decklet-review--render-card :meta)))
                           seen)
                     "")))
          (decklet-review--handle-grade 3)
          (decklet-review-undo)
          ;; The DB row now holds the rated state...
          (should (eq :learning
                      (decklet-card-meta-effective-state
                       (decklet-get-card-meta id))))
          ;; ...but the undo render shows the card as it was
          ;; before the rating being replaced.
          (should (equal (cons id :new) (car seen))))))))

;;; Queue invalidation

(ert-deftest decklet-test-review-rerate-removes-card-from-pending-queue ()
  "Re-rating a card during undo drops any copy waiting in the pending queue."
  (decklet-test--with-temp-db
    (let ((decklet-review-order '((:filter (state :new) :order (:added :asc))))
          (a (plist-get (decklet-add-card "a") :card-id))
          (b (plist-get (decklet-add-card "b") :card-id)))
      (decklet-test-review--in-session
        (setq decklet-current-card-id a
              decklet-review--due-card-ids (list b))
        ;; Skip A and B so the queue refills with (A B), then undo to B.
        (decklet-review-next-card)
        (decklet-review-next-card)
        (should (eql a decklet-current-card-id))
        (decklet-review-undo)
        (should (eql b decklet-current-card-id))
        ;; Grade B, confirm A and grade A; B must not pop out again.
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (decklet-review--handle-grade 3)
          (should (eql a decklet-current-card-id))
          (decklet-review--handle-grade 3))
        (should-not (get-buffer decklet-review-buffer-name))))))

(ert-deftest decklet-test-review-retag-drops-pending-queue ()
  "Changing a card's tags drops the pending queue, while hint edits keep it."
  (decklet-test--with-temp-db
    (let* ((id (plist-get (decklet-add-card "rose") :card-id))
           (decklet-review--due-card-ids (list id)))
      (decklet-set-card-hint id "flower")
      (should (equal decklet-review--due-card-ids (list id)))
      (decklet-set-card-tags id '("medicine"))
      (should-not decklet-review--due-card-ids))))

(ert-deftest decklet-test-review-custom-queue-function-scopes-to-session ()
  "A dynamically bound `decklet-review-queue-function' stays scoped to that session."
  (decklet-test--with-temp-db
    (let* ((due-far (decklet-test--ts (time-add (current-time) (* 365 86400))))
           (a (decklet-test--add-card-meta "alpha" :state :review :due due-far))
           (b (decklet-test--add-card-meta "beta" :state :review :due due-far)))
      (let* ((calls 0)
             (custom-fn (lambda ()
                          (setq calls (1+ calls))
                          (when (= calls 1)
                            (list b a)))))
        (let ((decklet-review-queue-function custom-fn))
          (decklet-review))
        (with-current-buffer decklet-review-buffer-name
          (should (eql b decklet-current-card-id))
          (decklet-review-next-card)
          (should (eql a decklet-current-card-id))
          ;; Draining calls `custom-fn' again (returns nil) and closes the session.
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
            (decklet-review-next-card)))
        (should (= calls 2))
        (should-not (get-buffer decklet-review-buffer-name))))))

(provide 'decklet-review-test)
;;; decklet-review-test.el ends here
