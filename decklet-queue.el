;;; decklet-queue.el --- Review queue for Decklet -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Yilin Zhang

;;; Commentary:

;; Builds the review queue from `decklet-review-order'.  It assigns due
;; cards to order groups, applies daily limits from the review log, and
;; computes the review counters.

;;; Code:

(require 'cl-lib)
(require 'seq)

(require 'decklet-core)
(require 'decklet-scheduler)
(require 'decklet-db)
(require 'decklet-review-log)

;; Cache

(defvar decklet-queue--cache nil
  "Inputs and result of the most recent `decklet-queue--build'.")

(defun decklet-queue--clear-cache ()
  "Drop the cached review queue."
  (setq decklet-queue--cache nil))

(add-hook 'decklet-db-pre-disconnect-hook #'decklet-queue--clear-cache)

;; List ordering and placement

(defun decklet-queue--shuffle (items)
  "Return a randomly shuffled copy of ITEMS."
  (let* ((vec (vconcat items))
         (len (length vec)))
    (dotimes (i len)
      (let* ((j (+ i (random (- len i))))
             (tmp (aref vec i)))
        (aset vec i (aref vec j))
        (aset vec j tmp)))
    (append vec nil)))

(defun decklet-queue--sort (items field direction)
  "Return ITEMS sorted by FIELD in DIRECTION (:asc or :desc).
Missing values sort smallest.  Ties break by :card-id."
  (let ((less-p (lambda (a b)
                  (let ((val-a (plist-get a field))
                        (val-b (plist-get b field)))
                    (cond ((equal val-a val-b)
                           (< (plist-get a :card-id) (plist-get b :card-id)))
                          ((null val-a) t)
                          ((null val-b) nil)
                          ((numberp val-a) (< val-a val-b))
                          (t (string< val-a val-b)))))))
    (sort (copy-sequence items)
          (if (eq direction :asc)
              less-p
            (lambda (a b) (funcall less-p b a))))))

(defun decklet-queue--interleave-evenly (base items)
  "Distribute ITEMS evenly through BASE, preserving relative order.
ITEMS land at half-stride offsets, away from both ends when BASE is non-empty."
  (cond
   ((null items) (copy-sequence base))
   ((null base) (copy-sequence items))
   (t
    (let* ((total (+ (length base) (length items)))
           (stride (/ (float total) (length items)))
           (placed 0)
           (result nil))
      (dotimes (i total)
        ;; Half-stride offset keeps the first slot for BASE.
        (let ((slot (round (* (+ placed 0.5) stride))))
          (if (and items (or (null base) (= i slot)))
              (progn
                (push (pop items) result)
                (setq placed (1+ placed)))
            (push (pop base) result))))
      (nreverse result)))))

;; Rule validation and matching

(defun decklet-queue--validate-filter (filter)
  "Signal an error if review FILTER is malformed."
  (pcase filter
    (`(state . ,states)
     (unless (and states
                  (cl-every (lambda (state)
                              (memq state '(:new :learning :relearning :review)))
                            states))
       (error "Invalid review filter: %S" filter)))
    (`(tag ,name)
     (unless (stringp name)
       (error "Invalid review filter: %S" filter))
     (decklet-normalize-tags (list name)))
    (`(not ,inner)
     (decklet-queue--validate-filter inner))
    (`(,(or 'and 'or) . ,subfilters)
     (unless subfilters
       (error "Invalid review filter: %S" filter))
     (mapc #'decklet-queue--validate-filter subfilters))
    (_ (error "Invalid review filter: %S" filter))))

(defun decklet-queue--validate-order (groups)
  "Signal an error if review GROUPS is malformed."
  (dolist (group groups)
    ;; `&key' rejects unknown keys and odd plists, and `filter-p' checks :filter.
    (cl-destructuring-bind (&key (filter nil filter-p) order limit spread) group
      (ignore spread)
      (unless filter-p
        (error "Review group is missing :filter: %S" group))
      (decklet-queue--validate-filter filter)
      (pcase order
        ((or 'nil :shuffle))
        (`(,field ,direction)
         (unless (and (memq field '(:due :added :last-review
                                         :stability :difficulty))
                      (memq direction '(:asc :desc)))
           (error "Invalid review :order: %S" order)))
        (_ (error "Invalid review :order: %S" order)))
      (unless (or (null limit) (natnump limit))
        (error "Invalid review :limit: %S" limit)))))

(defun decklet-queue--match-filter (filter state tags)
  "Return non-nil when FILTER matches a card's STATE and TAGS."
  (pcase filter
    (`(state . ,states) (memq state states))
    (`(tag ,name) (member name tags))
    (`(not ,inner) (not (decklet-queue--match-filter inner state tags)))
    (`(and . ,subfilters)
     (cl-every (lambda (subfilter)
                 (decklet-queue--match-filter subfilter state tags))
               subfilters))
    (`(or . ,subfilters)
     (cl-some (lambda (subfilter)
                (decklet-queue--match-filter subfilter state tags))
              subfilters))))

(defcustom decklet-review-order
  '((:filter (state :learning :relearning) :order (:due :asc))
    (:filter (state :review) :order :shuffle)
    (:filter (state :new) :order (:added :desc)))
  "Rules for selecting and placing due cards.
Each entry is a plist with keys:
  :filter  required filter expression, built from (state STATE...) with
           STATE in (:new :learning :relearning :review), (tag NAME),
           (and ...), (or ...), and (not ...).  A due card belongs to
           the first matching group.
  :order   optional ordering, either :shuffle or (FIELD DIRECTION) where
           FIELD is :due, :added, :last-review, :stability or
           :difficulty and DIRECTION is :asc or :desc.
  :limit   optional daily cap N, minus cards handed out today (0 pauses).
  :spread  when non-nil, interleave evenly into the queue built so far.

See docs/customization.md for examples."
  :type '(repeat
          (plist :options
                 ((:filter sexp)
                  (:order (choice (const :tag "Default" nil)
                                  (const :tag "Shuffle" :shuffle)
                                  (list (choice (const :due)
                                                (const :added)
                                                (const :last-review)
                                                (const :stability)
                                                (const :difficulty))
                                        (choice (const :asc)
                                                (const :desc)))))
                  (:limit (choice (const :tag "Unlimited" nil) natnum))
                  (:spread boolean))))
  :set (lambda (symbol value)
         (decklet-queue--validate-order value)
         (set-default symbol value))
  :group 'decklet-review)

;; Queue building

(defun decklet-queue--find-group (groups tag-map card-id state)
  "Return the index of the first group in GROUPS matching CARD-ID and STATE.
TAG-MAP maps card ids to tag lists, or nil."
  ;; Deleted cards have no tags, so only untagged filters match.
  (let ((tags (and tag-map (gethash card-id tag-map))))
    (cl-position-if (lambda (group)
                      (decklet-queue--match-filter
                       (plist-get group :filter) state tags))
                    groups)))

(defun decklet-queue--partition-due (groups tag-map due-cards)
  "Partition DUE-CARDS into one list per group in GROUPS, using TAG-MAP."
  (let ((cards-by-group (make-vector (length groups) nil)))
    (dolist (card due-cards)
      (when-let* ((group-idx (decklet-queue--find-group
                              groups tag-map
                              (plist-get card :card-id)
                              (plist-get card :effective-state))))
        (push card (aref cards-by-group group-idx))))
    (mapcar #'nreverse cards-by-group)))

(defun decklet-queue--count-used (groups tag-map ratings)
  "Count distinct cards in RATINGS per group in GROUPS, using TAG-MAP."
  (let ((card-ids-by-group (make-vector (length groups) nil)))
    (dolist (rating ratings)
      ;; Route each rating by the card's state before that rating happened.
      (let* ((card-id (plist-get rating :card_id))
             (pre-state (decklet--normalize-fsrs-state
                         (plist-get rating :pre_effective_state)))
             (group-idx (decklet-queue--find-group
                         groups tag-map card-id pre-state)))
        ;; Count each card at most once per group, even if rated several times.
        (when group-idx
          (cl-pushnew card-id (aref card-ids-by-group group-idx) :test #'eql))))
    (mapcar #'length card-ids-by-group)))

(defun decklet-queue--merge-groups (groups due-cards-by-group used-counts-by-group)
  "Order, cap, and merge DUE-CARDS-BY-GROUP into one queue.
Uses GROUPS for rules and USED-COUNTS-BY-GROUP for daily caps.
Return a plist with :queue and :limited."
  (let ((queue nil)
        (limited nil))
    (cl-loop
     for group in groups
     for group-cards in due-cards-by-group
     for used-count in used-counts-by-group
     do (let* ((order (plist-get group :order))
               (limit (plist-get group :limit))
               (spread (plist-get group :spread))
               ;; 1. Order the group's due cards.
               (ordered-cards
                (pcase order
                  ('nil group-cards)
                  (:shuffle (decklet-queue--shuffle group-cards))
                  (`(,field ,direction)
                   (decklet-queue--sort group-cards field direction))))
               ;; 2. Apply the daily cap, minus cards already served today.
               (picked-cards
                (if limit
                    (seq-take ordered-cards (max 0 (- limit used-count)))
                  ordered-cards)))
          (when (< (length picked-cards) (length group-cards))
            (setq limited t))
          ;; 3. Place into the queue so far (interleave or append).
          (setq queue (if spread
                          (decklet-queue--interleave-evenly queue picked-cards)
                        (append queue picked-cards)))))
    (list :queue queue :limited limited)))

(defun decklet-queue--build (&optional time)
  "Build the review queue for TIME, reusing the cache when inputs match.
Return a plist with keys:
  :due      all due cards
  :queue    ordered cards offered by `decklet-review-order'
  :limited  non-nil when a daily limit held cards back"
  (decklet-queue--validate-order decklet-review-order)
  (let* ((now (or time (current-time)))
         (day-start (decklet-day-start-time now))
         (due-cards (decklet-db--due-items now))
         (ratings-today (decklet-review-log--ratings-since day-start))
         ;; Only query the tag table when a rule actually filters by tag.
         (tag-map (when (memq 'tag (flatten-tree decklet-review-order))
                    (decklet-db--tag-map)))
         (due-cards-by-group (decklet-queue--partition-due
                              decklet-review-order tag-map due-cards))
         (used-counts-by-group (decklet-queue--count-used
                                decklet-review-order tag-map ratings-today))
         (cache-key (list day-start (copy-tree decklet-review-order)
                          due-cards-by-group used-counts-by-group)))
    (unless (equal cache-key (car decklet-queue--cache))
      (setq decklet-queue--cache
            (cons cache-key (decklet-queue--merge-groups
                             decklet-review-order
                             due-cards-by-group
                             used-counts-by-group))))
    `(:due ,due-cards ,@(cdr decklet-queue--cache))))

;; Public API and counters

(defun decklet-queue-due-card-ids ()
  "Return card ids due for review according to `decklet-review-order'."
  (mapcar (lambda (card) (plist-get card :card-id))
          (plist-get (decklet-queue--build) :queue)))

(defun decklet-queue--counts ()
  "Return the review counter plist.
Keys:
  :reviewed  cards rated today
  :due-review, :due-learning, :new
             due cards in each state
  :due-review-remaining, :due-learning-remaining, :new-remaining
             cards still offered by the queue
  :limited   non-nil when a daily limit held cards back"
  (let* ((now (current-time))
         (queue-data (decklet-queue--build now)))
    (cl-flet ((count-in (key &rest states)
                (cl-count-if (lambda (card)
                               (memq (plist-get card :effective-state) states))
                             (plist-get queue-data key))))
      (list :reviewed (decklet-db--reviewed-count
                       (decklet-day-start-time now)
                       (decklet--next-day-start-time now))
            :due-review (count-in :due :review)
            :due-learning (count-in :due :learning :relearning)
            :new (count-in :due :new)
            :due-review-remaining (count-in :queue :review)
            :due-learning-remaining (count-in :queue :learning :relearning)
            :new-remaining (count-in :queue :new)
            :limited (plist-get queue-data :limited)))))

(provide 'decklet-queue)
;;; decklet-queue.el ends here
