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

(defun decklet-test-review--seed (card-ids)
  "Seed the review session with CARD-IDS and display the first card."
  (setq decklet-review--queue card-ids
        decklet-review--day (decklet-day-start-time))
  (decklet-review--step-forward))

(defun decklet-test-review--new-card (word &rest tags)
  "Create a new card for WORD with TAGS and return its card id."
  (let ((id (decklet-test--add-card-meta word :last-review nil
                                         :timestamp "20250101T000000Z")))
    (decklet-set-card-tags id tags)
    id))

;;; Queue order and placement

(ert-deftest decklet-test-review-queue-spread-distributes-group ()
  "A spread group is interleaved into what the preceding groups gathered."
  (decklet-test--with-temp-db
    (let* ((decklet-review-order
            '((:filter (state :review) :order (:due :asc))
              (:filter (state :new) :order (:added :asc) :spread t)))
           (now (current-time))
           (at (lambda (secs)
                 (decklet-test--ts (time-add now (seconds-to-time secs))))))
      (dolist (pair '(("review-a" . -300) ("review-b" . -200) ("review-c" . -100)))
        (decklet-test--add-card-meta
         (car pair) :added-date (funcall at -172800) :last-review (funcall at -90000)
         :due (funcall at (cdr pair))))
      (decklet-test--add-card-meta "new-a" :last-review nil
                                   :added-date (funcall at 0)
                                   :due (funcall at 0))
      ;; With three review cards, the one new card lands at the
      ;; half-stride offset, away from both ends.
      (should (equal (decklet-queue-due-card-ids)
                     (mapcar #'decklet-test--card-id
                             '("review-a" "review-b" "new-a" "review-c")))))))

(ert-deftest decklet-test-review-queue-first-matching-group-owns-card ()
  "A card belongs to the first group whose filter matches it.
It stays there when that group's limit is spent, so it never reaches a
later group that would also match."
  (decklet-test--with-temp-db
    (let ((decklet-review-order
           '((:filter (and (state :new) (tag "botany")) :limit 1)
             (:filter (and (state :new) (tag "medicine")) :order :shuffle)
             (:filter (state :new) :order :shuffle)))
          (rose (decklet-test-review--new-card "rose" "botany"))
          (_shared (decklet-test-review--new-card "shared" "botany" "medicine"))
          (medical (decklet-test-review--new-card "medical" "medicine"))
          (plain (decklet-test-review--new-card "plain")))
      (should (equal (decklet-queue-due-card-ids) (list rose medical plain)))
      (should (= (plist-get (decklet-review--refresh-counter) :new-remaining) 3)))))

(ert-deftest decklet-test-review-queue-filters-cover-every-state ()
  "Filters combine states and tags with `and', `or' and `not'."
  (decklet-test--with-temp-db
    (let ((decklet-review-order
           '((:filter (and (state :learning :relearning)
                           (tag "botany")
                           (not (tag "paused")))
                      :order (:due :asc))
             (:filter (and (state :review)
                           (or (tag "medicine") (tag "astronomy")))
                      :order :shuffle)
             (:filter (and (state :new) (tag "botany")) :order :shuffle)))
          (expected nil))
      (dolist (state '(:learning :relearning :review))
        (let ((id (decklet-test--add-card-meta (symbol-name state) :state state
                                               :timestamp "20250101T000000Z")))
          (decklet-set-card-tags id (if (eq state :review) '("medicine") '("botany")))
          (push id expected)))
      (push (decklet-test-review--new-card "new" "botany") expected)
      ;; A paused learning card matches no group, so it is never offered.
      (decklet-set-card-tags
       (decklet-test--add-card-meta "blocked" :state :learning
                                    :timestamp "20250101T000000Z")
       '("botany" "paused"))
      (should (equal (sort (decklet-queue-due-card-ids) #'<) (sort expected #'<))))))

(ert-deftest decklet-test-review-order-validation ()
  "The review-order grammar accepts its documented forms and rejects the rest."
  (dolist (order '(((:filter (state :learning :relearning) :order (:due :asc))
                    (:filter (state :review) :order :shuffle :limit 120)
                    (:filter (state :new) :order (:added :desc) :limit 10 :spread t))
                   ;; A zero limit pauses a group, and optional keys can be omitted.
                   ((:filter (state :new) :limit 0)
                    (:filter (state :review)))
                   ;; Filters nest, and any field sorts any group.
                   ((:filter (and (state :new) (tag "a") (not (tag "b")))
                             :order :shuffle)
                    (:filter (or (state :review) (tag "c"))
                             :order (:stability :desc)))))
    (decklet-review--validate-order order))
  (dolist (order '(;; States are keywords.
                   ((:filter (state new)))
                   ((:filter (tag "bad tag")))
                   ((:filter (and)))
                   ((:filter (not (tag "a") (tag "b"))))
                   ((:filter (state :new) :order (:due :sideways)))
                   ((:filter (state :new) :limit -1))
                   ;; Unknown or missing required keys.
                   ((:filter (state :new) :bogus t))
                   ((:order :shuffle))
                   ;; Not a plist.
                   (((state :new) :order :shuffle))
                   ((:filter))))
    (should-error (decklet-review--validate-order order))))

;;; Daily limits and counters

(ert-deftest decklet-test-review-daily-limit-is-a-whole-day-budget ()
  "A daily limit counts today's ratings, so cards graded earlier use it up.
Ratings from earlier days do not count, and a voided rating refunds
its slot."
  (decklet-test--with-temp-db
    (let ((decklet-review-order
           '((:filter (state :new) :order (:added :asc) :limit 2))))
      (dolist (word '("new-a" "new-b" "new-c"))
        (decklet-test--add-card-meta word :last-review nil
                                     :timestamp "20250101T000000Z"))
      (decklet-test--log-rated "new" "20250101T000000Z")
      (should (equal (decklet-queue-due-card-ids)
                     (mapcar #'decklet-test--card-id '("new-a" "new-b"))))
      (let ((first (decklet-test--log-rated "new")))
        (should (equal (decklet-queue-due-card-ids)
                       (list (decklet-test--card-id "new-a"))))
        (decklet-test--log-rated "new")
        (should-not (decklet-queue-due-card-ids))
        (decklet-review-log-append-void first))
      (should (equal (decklet-queue-due-card-ids)
                     (list (decklet-test--card-id "new-a")))))))

(ert-deftest decklet-test-review-limit-counts-each-card-once ()
  "Ratings of one card count once against its group's limit.
That holds when its state changes between ratings within the group."
  (decklet-test--with-temp-db
    (let ((decklet-review-order
           '((:filter (state :learning :relearning) :limit 2))))
      (dolist (word '("learn-a" "learn-b"))
        (decklet-test--add-card-meta word :state :learning))
      (dolist (state '("learning" "learning" "relearning"))
        (decklet-test--log-rated state nil 999))
      (should (= 1 (length (decklet-queue-due-card-ids)))))))

(ert-deftest decklet-test-review-retrospective-budget-and-restart ()
  "Current tags regroup today's history, including after restarting the DB."
  (decklet-test--with-temp-db
    (let* ((decklet-review-order
            '((:filter (and (state :new) (tag "botany")) :order :shuffle :limit 1)
              (:filter (and (state :new) (tag "medicine")) :order :shuffle :limit 1)
              (:filter (state :new) :order :shuffle :limit 5)))
           (rated (decklet-test-review--new-card "rose" "botany"))
           (plant (decklet-test-review--new-card "lily" "botany"))
           (medical (decklet-test-review--new-card "itis" "medicine")))
      (decklet-rate-card rated 4)
      (should (equal (decklet-queue-due-card-ids) (list medical)))
      (let ((before (decklet-test--read-log)))
        (decklet-set-card-tags rated '("medicine"))
        (should (equal before (decklet-test--read-log))))
      (should (equal (decklet-queue-due-card-ids) (list plant)))
      (should (= (plist-get (decklet-review--refresh-counter) :new-remaining) 1))
      (decklet-db--disconnect)
      (should (equal (decklet-queue-due-card-ids) (list plant)))
      (let ((future (time-add (decklet--next-day-start-time) 60)))
        (should (= (length (plist-get (decklet-review--build-queue future) :queue)) 2))))))

(ert-deftest decklet-test-review-counts-report-due-cards-and-allowance ()
  "Counts report the cards due today and what today still offers.
A daily limit lowers the `-remaining' count and sets `:limited'."
  (decklet-test--with-temp-db
    (let* ((now (current-time))
           (ts-now (decklet-test--ts now))
           (ts-old "20250101T000000Z")
           (ts-future (decklet-test--ts
                       (time-add (decklet--next-day-start-time now) 3600))))
      (decklet-test--add-card-meta "reviewed" :added-date ts-old :last-review ts-now
                                   :due ts-future)
      (decklet-test--add-card-meta "due-review" :timestamp ts-old)
      (decklet-test--add-card-meta "due-learning" :timestamp ts-old :state :learning)
      (decklet-test--add-card-meta "new-card" :last-review nil :timestamp ts-old)
      ;; Not due yet, so neither the queue nor the counters include it.
      (decklet-test--add-card-meta "new-later" :last-review nil :added-date ts-old
                                   :due ts-future)
      (let ((counts (decklet-review--refresh-counter)))
        (should (= 1 (plist-get counts :reviewed)))
        (should (= 1 (plist-get counts :due-review-remaining)))
        (should (= 1 (plist-get counts :due-learning-remaining)))
        (should (= 1 (plist-get counts :new-remaining)))
        (should-not (plist-get counts :limited)))
      (let* ((decklet-review-order
              '((:filter (state :learning :relearning) :order (:due :asc))
                (:filter (state :review) :order :shuffle)
                (:filter (state :new) :order :shuffle :limit 0)))
             (counts (decklet-review--refresh-counter)))
        (should (= 0 (plist-get counts :new-remaining)))
        (should (plist-get counts :limited))))))

;;; Grading

(ert-deftest decklet-test-review-daily-goal-hook-fires-once ()
  "The daily-goal hook fires once, on the rating that reaches the goal."
  (decklet-test--with-temp-db
    (let* ((ids (mapcar (lambda (word)
                          (plist-get (decklet-add-card word) :card-id))
                        '("first" "second" "third")))
           (decklet-review-daily-goal 1)
           (hook-count 0)
           (decklet-review-daily-goal-reached-hook
            (list (lambda () (cl-incf hook-count)))))
      (decklet-test-review--in-session
        (decklet-review--refresh-counter)
        (decklet-test-review--seed ids)
        (decklet-review--handle-grade 3)
        (decklet-review--handle-grade 3))
      (should (= hook-count 1)))))

;;; Trail and undo

(ert-deftest decklet-test-review-undo-walks-back-and-forward ()
  "Undo steps backward along the trail without touching the DB.
Stepping forward returns to each visited card and resumes at the tip."
  (decklet-test--with-temp-db
    (dolist (word '("a" "b" "c")) (decklet-add-card word))
    (let ((a (decklet-test--card-id "a"))
          (b (decklet-test--card-id "b"))
          (c (decklet-test--card-id "c")))
      (decklet-test-review--in-session
        (decklet-test-review--seed (list a b c))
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
        (decklet-test-review--seed (list a b c))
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
        (decklet-test-review--seed (list a b c))
        (decklet-review--handle-grade 1)
        ;; Simulate A becoming due again after B is reviewed, with C still
        ;; pending so the session stays open for undo.
        (setq decklet-review--queue (list a c))
        (decklet-review--handle-grade 3)
        (should (eql a decklet-current-card-id))
        (decklet-review--handle-grade 3)
        (should (eql c decklet-current-card-id))
        (dotimes (_ 3) (decklet-review-undo))
        (should (eql a decklet-current-card-id))
        (decklet-review--handle-grade 4)
        ;; Re-rating A dropped A's later review; stepping forward over B resumes at C.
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
  "While revisiting a rated entry, the review buffer renders its pre-rating meta.
Re-rating applies the new grade to the trail entry's `:pre-meta', so the
predicted intervals must come from that state too."
  (decklet-test--with-temp-db
    (let* ((id (plist-get (decklet-add-card "lucid") :card-id))
           ;; A second due card keeps the session open after the grade.
           (other (plist-get (decklet-add-card "vivid") :card-id))
           (seen nil))
      (decklet-test-review--in-session
        (decklet-test-review--seed (list id other))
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
          ;; ...but the revisited render shows the card as it was
          ;; before the rating being replaced.
          (should (equal (cons id :new) (car seen))))))))

(ert-deftest decklet-test-review-rerate-removes-card-from-pending-queue ()
  "Re-rating a card during undo drops any copy waiting in the pending queue."
  (decklet-test--with-temp-db
    (let ((decklet-review-order '((:filter (state :new) :order (:added :asc))))
          (a (plist-get (decklet-add-card "a") :card-id))
          (b (plist-get (decklet-add-card "b") :card-id)))
      (decklet-test-review--in-session
        (decklet-test-review--seed (list a b))
        ;; Skip A and B so the queue refills with (A B), then undo to B.
        (decklet-review-next-card)
        (decklet-review-next-card)
        (should (eql a decklet-current-card-id))
        (decklet-review-undo)
        (should (eql b decklet-current-card-id))
        ;; Grade B, step to A and grade A; B must not pop out again.
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (decklet-review--handle-grade 3)
          (should (eql a decklet-current-card-id))
          (decklet-review--handle-grade 3))
        (should-not (get-buffer decklet-review-buffer-name))))))

;;; Session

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
