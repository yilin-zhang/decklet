;;; decklet-review.el --- Review mode for Decklet -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Yilin Zhang

;;; Commentary:

;; Review queue, session trail, and FSRS review UI.

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'seq)

(require 'decklet-core)
(require 'decklet-scheduler)
(require 'decklet-db)
(require 'decklet-deck)
(require 'decklet-card-back)
(require 'decklet-lookup)
(require 'decklet-review-log)
(require 'decklet-backup)

(defgroup decklet-review nil
  "Review mode for Decklet."
  :group 'decklet)

;;; Customization

(defcustom decklet-review-queue-function #'decklet-queue-due-card-ids
  "Function returning the list of card ids to review.
Called with no arguments.  Bind dynamically around `decklet-review' to
run a session over a custom queue.  The review session captures that
function for its lifetime."
  :type 'function
  :group 'decklet-review)

(defcustom decklet-review-daily-goal nil
  "Number of words to review per day.
When nil, disable daily goal tracking and related UI."
  :type '(choice (const :tag "Disable" nil) integer)
  :group 'decklet-review)

(defcustom decklet-review-hint-delay 1.5
  "Delay in seconds before the hint is revealed.
When nil, the hint is shown immediately alongside the word."
  :type '(choice (const :tag "No delay" nil) number)
  :group 'decklet-review)

(defcustom decklet-review-hide-cursor t
  "Whether to hide the cursor in the review buffer."
  :type 'boolean
  :group 'decklet-review)

(defcustom decklet-review-enable-interval-labels t
  "Whether to show projected intervals next to rating options.
When non-nil, review mode shows compact labels such as (10m) for
Again/Hard/Good/Easy based on the current card state and FSRS prediction."
  :type 'boolean
  :group 'decklet-review)

(defcustom decklet-review-hint-indicator "[HINT]"
  "Indicator string used by `decklet-review-component-hint'."
  :type 'string
  :group 'decklet-review)

(defcustom decklet-review-card-back-indicator "[BACK]"
  "Indicator string used by `decklet-review-component-card-back-indicator'."
  :type 'string
  :group 'decklet-review)

;; UI components

(defcustom decklet-review-fixed-components
  '(decklet-review-component-title
    decklet-review-component-separator
    decklet-review-component-counters
    decklet-review-component-separator
    decklet-review-component-daily-goal
    decklet-review-component-separator
    decklet-review-component-rates
    decklet-review-component-separator
    decklet-review-component-linebreak
    decklet-review-component-word
    decklet-review-component-linebreak
    decklet-review-component-separator)
  "Components used for vertical centering and rendered before floating components.
Each entry is a component function, or a list of component functions
whose outputs are joined on one line."
  :type '(repeat (choice function (repeat function)))
  :group 'decklet-review)

(defcustom decklet-review-floating-components
  '(decklet-review-component-linebreak
    decklet-review-component-hint
    decklet-review-component-linebreak
    decklet-review-component-card-back-indicator)
  "Components rendered after the fixed block and excluded from centering.
Entries take the same forms as in `decklet-review-fixed-components'."
  :type '(repeat (choice function (repeat function)))
  :group 'decklet-review)

(defcustom decklet-review-daily-goal-progress-steps 50
  "Number of steps used in the daily goal progress bar."
  :type 'natnum
  :group 'decklet-review)

(defcustom decklet-review-fill-column 50
  "Column beyond which automatic line-wrapping should happen."
  :type 'integer
  :group 'decklet-review)

;;; Faces

(defface decklet-review-word-face
  '((t :inherit decklet-color-word :weight bold :height 1.5))
  "Face for displaying the current word."
  :group 'decklet-review)

(defface decklet-review-state-new-face
  '((t :inherit decklet-color-state-new :weight bold :height 1.2))
  "Face for displaying the `NEW WORD' status."
  :group 'decklet-review)

(defface decklet-review-state-learning-face
  '((t :inherit decklet-color-state-learning :weight bold :height 1.2))
  "Face for displaying the `LEARNING' status."
  :group 'decklet-review)

(defface decklet-review-state-review-face
  '((t :inherit decklet-color-state-review :weight bold :height 1.2))
  "Face for displaying the `REVIEWING' status."
  :group 'decklet-review)

(defface decklet-review-counter-new-face
  '((t :inherit decklet-color-state-new :weight bold :underline t))
  "Face for displaying the number of new words."
  :group 'decklet-review)

(defface decklet-review-counter-reviewed-face
  '((t :inherit default :weight bold :underline t))
  "Face for displaying reviewed numbers."
  :group 'decklet-review)

(defface decklet-review-counter-review-face
  '((t :inherit decklet-color-state-review :weight bold :underline t))
  "Face for displaying review-due numbers."
  :group 'decklet-review)

(defface decklet-review-counter-due-face
  '((t :inherit decklet-color-state-learning :weight bold :underline t))
  "Face for displaying learning-due numbers."
  :group 'decklet-review)

(defface decklet-review-state-goal-face
  '((t :inherit decklet-color-state-review :weight bold))
  "Face for displaying the `DAILY GOAL REACHED' status."
  :group 'decklet-review)

(defface decklet-review-state-progress-face
  '((t :inherit default))
  "Face for displaying the daily goal progress bar."
  :group 'decklet-review)

(defface decklet-review-rating-interval-face
  '((t :inherit shadow))
  "Face for displaying rating interval hints."
  :group 'decklet-review)

(defface decklet-review-separator-face
  '((t :inherit shadow :weight bold))
  "Face for horizontal separators."
  :group 'decklet-review)

(defface decklet-review-hint-indicator-face
  '((t :inherit decklet-color-hint :weight bold))
  "Face for displaying the hint placeholder."
  :group 'decklet-review)

(defface decklet-review-card-back-indicator-face
  '((t :inherit decklet-color-card-back :weight bold))
  "Face for the card back indicator in the review UI."
  :group 'decklet-review)

(defface decklet-review-undo-highlight-face
  '((t :inherit bold :box t))
  "Face for highlighting the previous rating on an undone card."
  :group 'decklet-review)

;;; Hooks

(defcustom decklet-review-start-hook nil
  "Hook run when Decklet review session starts."
  :type 'hook
  :group 'decklet-review)

(defcustom decklet-review-quit-hook nil
  "Hook run when Decklet review quits/cleans up."
  :type 'hook
  :group 'decklet-review)

(defcustom decklet-review-next-card-hook nil
  "Hook run when Decklet switches to the next word."
  :type 'hook
  :group 'decklet-review)

(defcustom decklet-review-daily-goal-reached-hook nil
  "Hook run once when the daily goal is reached."
  :type 'hook
  :group 'decklet-review)

;;; Session and UI state

(defvar decklet-review-mode-map)

(defvar decklet-review-buffer-name "*Decklet Review*"
  "Name of the buffer used for reviews.")

(defvar decklet-review--queue-function nil
  "Queue function captured for the active review session.")

(defvar decklet-review--separator-width 0
  "Current separator width used by `decklet-review-component-separator'.")

(defvar decklet-review--state-display-hint nil
  "Non-nil when the hint is shown in full.")

(defvar decklet-review--hint-timer nil
  "Delay timer for hint display.")

(defvar decklet-review--render-card nil
  "Card plist being rendered, with `:meta' set to pre-rating state when available.")

(defvar decklet-review--trail nil
  "Chronological list of cards visited in the current review session.
Each entry is a plist (:card-id :pre-meta :grade :log-id).  Unrated or
skipped entries have nil :grade and :log-id.")

(defvar decklet-review--cursor nil
  "Zero-based index into `decklet-review--trail' of the card on screen.")

(defvar decklet-review--queue nil
  "List of pending card ids queued for the current review session.")

(defvar decklet-review--day nil
  "Review day when `decklet-review--queue' was built.")

(defvar decklet-review--grading nil
  "Non-nil while the review UI is committing a grade.")

(defvar decklet-review--counter
  '(:reviewed 0 :due-review-remaining 0 :due-learning-remaining 0
              :new-remaining 0 :limited nil)
  "Review counters, updated by `decklet-review--refresh-counter'.
Keys:
  :reviewed  cards rated today
  :due-review-remaining, :due-learning-remaining, :new-remaining
             cards still offered by the queue
  :limited   non-nil when a daily limit held cards back.")

;;; Review queue

(defun decklet-review--shuffle (items)
  "Return a randomly shuffled copy of ITEMS."
  (let* ((vec (vconcat items))
         (len (length vec)))
    (dotimes (i len)
      (let* ((j (+ i (random (- len i))))
             (tmp (aref vec i)))
        (aset vec i (aref vec j))
        (aset vec j tmp)))
    (append vec nil)))

(defun decklet-review--sort (items field direction)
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

(defun decklet-review--interleave-evenly (base items)
  "Distribute ITEMS evenly through BASE, preserving relative order.
ITEMS land at half-stride offsets, away from both ends when BASE is non-empty."
  (cond
   ((null items) base)
   ((null base) items)
   (t
    (let* ((total (+ (length base) (length items)))
           (stride (/ (float total) (length items)))
           (placed 0)
           (result nil))
      (dotimes (i total)
        ;; Offset by half a stride so BASE gets the first slot.  If rounding
        ;; pushes a slot too far, append remaining ITEMS once BASE runs out.
        (let ((slot (round (* (+ placed 0.5) stride))))
          (if (and items (or (null base) (= i slot)))
              (progn
                (push (pop items) result)
                (setq placed (1+ placed)))
            (push (pop base) result))))
      (nreverse result)))))

(defun decklet-review--validate-filter (filter)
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
     (decklet-review--validate-filter inner))
    (`(,(or 'and 'or) . ,subfilters)
     (unless subfilters
       (error "Invalid review filter: %S" filter))
     (mapc #'decklet-review--validate-filter subfilters))
    (_ (error "Invalid review filter: %S" filter))))

(defun decklet-review--validate-order (groups)
  "Signal an error if review GROUPS is malformed."
  (dolist (group groups)
    ;; `&key' rejects unknown keys and odd plists.  `filter-p' checks :filter.
    (cl-destructuring-bind (&key (filter nil filter-p) order limit spread) group
      (ignore spread)
      (unless filter-p
        (error "Review group is missing :filter: %S" group))
      (decklet-review--validate-filter filter)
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

(defun decklet-review--match-filter (filter state tags)
  "Return non-nil when FILTER matches a card's STATE and TAGS."
  (pcase filter
    (`(state . ,states) (memq state states))
    (`(tag ,name) (member name tags))
    (`(not ,inner) (not (decklet-review--match-filter inner state tags)))
    (`(and . ,subfilters)
     (cl-every (lambda (subfilter)
                 (decklet-review--match-filter subfilter state tags))
               subfilters))
    (`(or . ,subfilters)
     (cl-some (lambda (subfilter)
                (decklet-review--match-filter subfilter state tags))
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
         (decklet-review--validate-order value)
         (set-default symbol value)
         (setq decklet-review--queue nil))
  :group 'decklet-review)

(defun decklet-review--find-group (groups tag-map card-id state)
  "Return the index of the first group in GROUPS matching CARD-ID and STATE.
TAG-MAP maps card ids to tag lists, or nil."
  ;; Deleted cards have no tags, so only untagged filters match.
  (let ((tags (and tag-map (gethash card-id tag-map))))
    (cl-position-if (lambda (group)
                      (decklet-review--match-filter
                       (plist-get group :filter) state tags))
                    groups)))

(defun decklet-review--partition-due (groups tag-map due-cards)
  "Partition DUE-CARDS into one list per group in GROUPS, using TAG-MAP."
  (let ((cards-by-group (make-vector (length groups) nil)))
    (dolist (card due-cards)
      (when-let* ((group-idx (decklet-review--find-group
                              groups tag-map
                              (plist-get card :card-id)
                              (plist-get card :effective-state))))
        (push card (aref cards-by-group group-idx))))
    (mapcar #'nreverse cards-by-group)))

(defun decklet-review--count-used (groups tag-map ratings)
  "Count distinct cards in RATINGS per group in GROUPS, using TAG-MAP."
  (let ((card-ids-by-group (make-vector (length groups) nil)))
    (dolist (rating ratings)
      ;; Route each rating by the card's state before that rating happened.
      (let* ((card-id (plist-get rating :card_id))
             (pre-state (decklet--normalize-fsrs-state
                         (plist-get rating :pre_effective_state)))
             (group-idx (decklet-review--find-group
                         groups tag-map card-id pre-state)))
        ;; Count each card at most once per group, even if rated several times.
        (when group-idx
          (cl-pushnew card-id (aref card-ids-by-group group-idx) :test #'eql))))
    (mapcar #'length card-ids-by-group)))

(defun decklet-review--merge-groups (groups due-cards-by-group used-counts-by-group)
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
               (ordered-cards
                (pcase order
                  ('nil group-cards)
                  (:shuffle (decklet-review--shuffle group-cards))
                  (`(,field ,direction)
                   (decklet-review--sort group-cards field direction))))
               (picked-cards
                (if limit
                    (seq-take ordered-cards (max 0 (- limit used-count)))
                  ordered-cards)))
          ;; Only flag :limited when due cards were actually held back.
          (when (< (length picked-cards) (length group-cards))
            (setq limited t))
          (setq queue (if spread
                          (decklet-review--interleave-evenly queue picked-cards)
                        (append queue picked-cards)))))
    (list :queue queue :limited limited)))

(defun decklet-review--build-queue (&optional time)
  "Build the review queue for TIME.
Return a plist with keys:
  :queue    ordered cards offered by `decklet-review-order'
  :limited  non-nil when a daily limit held cards back"
  (decklet-review--validate-order decklet-review-order)
  (let* ((now (or time (current-time)))
         (day-start (decklet-day-start-time now))
         (due-cards (decklet-db--due-items now))
         (ratings-today (decklet-review-log--ratings-since day-start))
         ;; Only query the tag table when a rule actually filters by tag.
         (tag-map (when (memq 'tag (flatten-tree decklet-review-order))
                    (decklet-db--tag-map)))
         (due-cards-by-group (decklet-review--partition-due
                              decklet-review-order tag-map due-cards))
         (used-counts-by-group (decklet-review--count-used
                                decklet-review-order tag-map ratings-today)))
    (decklet-review--merge-groups
     decklet-review-order due-cards-by-group used-counts-by-group)))

(defun decklet-queue-due-card-ids ()
  "Return card ids due for review according to `decklet-review-order'."
  (mapcar (lambda (card) (plist-get card :card-id))
          (plist-get (decklet-review--build-queue) :queue)))

(defun decklet-review--refresh-counter ()
  "Recompute `decklet-review--counter' from database state and return it."
  (let ((now (current-time)))
    (pcase-let (((map :queue :limited) (decklet-review--build-queue now)))
      (cl-flet ((count-in (&rest states)
                  (cl-count-if (lambda (card)
                                 (memq (plist-get card :effective-state) states))
                               queue)))
        (setq decklet-review--counter
              (list :reviewed (decklet-db--reviewed-count
                               (decklet-day-start-time now)
                               (decklet--next-day-start-time now))
                    :due-review-remaining (count-in :review)
                    :due-learning-remaining (count-in :learning :relearning)
                    :new-remaining (count-in :new)
                    :limited limited))))))

;;; Formatting and layout

(defun decklet-review--string-max-line-width (text)
  "Return the maximum line width for TEXT."
  (apply #'max 0 (mapcar #'string-width (split-string text "\n"))))

(defun decklet-review--string-pixel-size (text)
  "Return the pixel (WIDTH . HEIGHT) of TEXT in the current buffer context."
  ;; Copy face remappings so zoomed text (`text-scale-mode') measures right.
  (let ((remap face-remapping-alist))
    (with-temp-buffer
      (let ((face-remapping-alist remap)
            (inhibit-modification-hooks t))
        (insert text)
        (buffer-text-pixel-size (current-buffer))))))

(defun decklet-review--center-padding (lines)
  "Return a padding string to center LINES as a block in the window.
The lines in the block are left-aligned within the centered block."
  (let* ((graphic-p (display-graphic-p))
         (body-width (window-body-width nil graphic-p))
         (max-line-width
          (apply #'max
                 (mapcar
                  (if graphic-p
                      (lambda (text)
                        (car (decklet-review--string-pixel-size text)))
                    #'string-width)
                  lines)))
         (padding (max 0 (/ (- body-width max-line-width) 2))))
    (if graphic-p
        (propertize " " 'display `(space :width (,padding)))
      (make-string padding ?\s))))

(defun decklet-review--center-text (text)
  "Center TEXT in the current window width.
Multi-line text is centered as one block, so its lines stay left-aligned."
  (let* ((lines (split-string text "\n"))
         (padding (decklet-review--center-padding lines)))
    (mapconcat (lambda (line)
                 (concat padding line))
               lines
               "\n")))

(defun decklet-fill-text (text width)
  "Wrap each line of TEXT to WIDTH and return the wrapped lines as a list.
Each element is centered as its own block when rendered."
  (mapcar (lambda (line) (string-fill (string-trim line) width))
          (string-split text "\n")))

(defun decklet-review--format-interval (seconds)
  "Return a human readable string for SECONDS."
  (cond
   ((< seconds 60) "<1m")
   ((< seconds 3600) (format "%dm" (floor (/ seconds 60))))
   ((< seconds 86400) (format "%dh" (floor (/ seconds 3600))))
   ((< seconds 2592000) (format "%dd" (floor (/ seconds 86400))))
   ((< seconds 31536000) (format "%dM" (floor (/ seconds 2592000))))
   (t (format "%dy" (floor (/ seconds 31536000))))))

(defun decklet-review--render-component (component)
  "Return the strings to display for COMPONENT, or nil.
COMPONENT is a component function or a list of them.  A list is joined on
one line.  For `decklet-review-component-separator', return :separator."
  (cond
   ((eq component 'decklet-review-component-separator) :separator)
   ((functionp component) (ensure-list (funcall component)))
   (t
    (let* ((outputs (delq nil (mapcar (lambda (fn)
                                        (if (eq fn 'decklet-review-component-space)
                                            :space
                                          (ensure-list (funcall fn))))
                                      component)))
           ;; Keep :space only when both neighbors are real outputs (lists).
           ;; Prepending nil lets the loop see what precedes the first item.
           (outputs (cl-loop for (before output after) on (cons nil outputs)
                             while output
                             if (not (eq output :space)) collect output
                             else if (and (consp before) (consp after))
                             collect (list " "))))
      ;; The last string of one output and the first of the next become one.
      (seq-reduce (lambda (joined output)
                    (append (butlast joined)
                            (list (concat (car (last joined)) (car output)))
                            (cdr output)))
                  (cdr outputs)
                  (car outputs))))))

(defun decklet-review--render-component-list (components)
  "Return the outputs of the component list COMPONENTS.
Components that return nil are dropped, and so are separators at the
start or right after another separator."
  (let ((outputs (delq nil (mapcar #'decklet-review--render-component components))))
    ;; Real outputs are lists, while nil (start) and :separator are not.
    (cl-loop for (before output) on (cons nil outputs)
             while output
             unless (and (eq output :separator) (not (consp before)))
             collect output)))

(defun decklet-review--center-outputs (outputs)
  "Return OUTPUTS as text, each string centered on its own lines.
An empty string stays empty so it is a blank line."
  (let* ((separator (or (decklet-review-component-separator) ""))
         (strings (mapcan (lambda (output)
                            (if (eq output :separator)
                                (list separator)
                              (copy-sequence output)))
                          outputs)))
    (concat (mapconcat (lambda (string)
                         (if (string-empty-p string)
                             string
                           (decklet-review--center-text string)))
                       strings "\n")
            "\n")))

(defun decklet-review--center-vertically (fixed-outputs floating-outputs)
  "Return FIXED-OUTPUTS and FLOATING-OUTPUTS as text.
FIXED-OUTPUTS is centered vertically in the window."
  (let* ((fixed-text (decklet-review--center-outputs fixed-outputs))
         (floating-text (decklet-review--center-outputs floating-outputs)))
    ;; Put the bottom of FIXED-OUTPUTS at the vertical midpoint so floating
    ;; hints and indicators below it never make the word jump.
    (if (display-graphic-p)
        ;; Trim trailing newlines so pixel measurement excludes blank lines.
        (let* ((measure-text (string-trim-right fixed-text "\n+"))
               (fixed-px (cdr (decklet-review--string-pixel-size measure-text)))
               (half-body-px (/ (window-body-height nil t) 2))
               (pad-px (max 0 (- half-body-px fixed-px)))
               (padding (if (> pad-px 0)
                            (concat (propertize " " 'display `(space :height (,pad-px)))
                                    "\n")
                          "")))
          (concat padding fixed-text floating-text))
      ;; TTY falls back to line counts.
      (let* ((fixed-lines (cl-count ?\n fixed-text))
             (half-body-lines (floor (window-body-height) 2))
             (pad-lines (max 0 (- half-body-lines fixed-lines))))
        (concat (make-string pad-lines ?\n) fixed-text floating-text)))))

(defun decklet-review--render-components ()
  "Render fixed and floating components with vertical centering for fixed ones."
  (let* ((fixed-outputs (decklet-review--render-component-list decklet-review-fixed-components))
         (floating-outputs (decklet-review--render-component-list decklet-review-floating-components))
         (content (apply #'append (seq-remove #'keywordp (append fixed-outputs floating-outputs)))))
    (if (null content)
        ""
      ;; The separator matches the widest content, clamped to the window width.
      (setq decklet-review--separator-width
            (min (max 1 (1- (window-body-width)))
                 (apply #'max (mapcar #'decklet-review--string-max-line-width content))))
      (decklet-review--center-vertically fixed-outputs floating-outputs))))

;;; Review components

(defun decklet-review-component-title ()
  "Return the title line for the review header."
  (pcase (decklet-card-meta-effective-state
          (plist-get decklet-review--render-card :meta))
    (:new
     (propertize "NEW WORD" 'face 'decklet-review-state-new-face))
    ((or :learning :relearning)
     (propertize "LEARNING" 'face 'decklet-review-state-learning-face))
    (_
     (propertize "REVIEWING" 'face 'decklet-review-state-review-face))))

(defun decklet-review-component-counters ()
  "Return the counter line.
The due and new figures count what is left to hand out today."
  (let* ((n-reviewed (plist-get decklet-review--counter :reviewed))
         (n-due-review (plist-get decklet-review--counter :due-review-remaining))
         (n-due-learning (plist-get decklet-review--counter :due-learning-remaining))
         (n-new (plist-get decklet-review--counter :new-remaining)))
    (format "%s reviewed / %s review due / %s learning due / %s new"
            (propertize (number-to-string n-reviewed)
                        'face 'decklet-review-counter-reviewed-face)
            (propertize (number-to-string n-due-review) 'face 'decklet-review-counter-review-face)
            (propertize (number-to-string n-due-learning) 'face 'decklet-review-counter-due-face)
            (propertize (number-to-string n-new) 'face 'decklet-review-counter-new-face))))

(defun decklet-review-component-daily-goal ()
  "Return the daily goal banner for the review buffer."
  (when (and decklet-review-daily-goal (> decklet-review-daily-goal 0))
    (let ((n-reviewed (plist-get decklet-review--counter :reviewed)))
      (if (>= n-reviewed decklet-review-daily-goal)
          (propertize "DAILY GOAL REACHED" 'face 'decklet-review-state-goal-face)
        (let* ((goal-progress (/ (float n-reviewed) decklet-review-daily-goal))
               (steps decklet-review-daily-goal-progress-steps)
               (completed-steps (round (* goal-progress steps)))
               (percentage (format "%.2f%%" (* 100 goal-progress)))
               (progress-bar (concat
                              (make-string completed-steps ?█)
                              (make-string (- steps completed-steps) ?░))))
          (list (propertize percentage 'face 'decklet-review-state-progress-face)
                (propertize progress-bar 'face 'decklet-review-state-progress-face)))))))

(defun decklet-review--make-rating-option (command label meta grade undo-grade)
  "Return the option string for COMMAND, labeled LABEL.
It shows COMMAND's key and, if enabled, the interval FSRS predicts for
META at GRADE.  LABEL is highlighted when UNDO-GRADE equals GRADE."
  (concat (when (where-is-internal command (list decklet-review-mode-map))
            (concat (substitute-command-keys
                     (format "\\<decklet-review-mode-map>\\[%s]" command))
                    " "))
          (if (and undo-grade (= undo-grade grade))
              (propertize label 'face 'decklet-review-undo-highlight-face)
            label)
          (if decklet-review-enable-interval-labels
              (propertize
               (format " (%s)"
                       (decklet-review--format-interval
                        (decklet--simulate-review-interval meta grade)))
               'face 'decklet-review-rating-interval-face)
            "")))

(defun decklet-review-component-rates ()
  "Return the rating options line.
On a rated trail entry, the previous rating is highlighted."
  (let* ((meta (plist-get decklet-review--render-card :meta))
         (undo-grade (plist-get (decklet-review--current-entry) :grade))
         (rating-options
          (list
           (decklet-review--make-rating-option
            'decklet-review-rate-again "Again" meta 1 undo-grade)
           (decklet-review--make-rating-option
            'decklet-review-rate-hard "Hard" meta 2 undo-grade)
           (decklet-review--make-rating-option
            'decklet-review-rate-good "Good" meta 3 undo-grade)
           (decklet-review--make-rating-option
            'decklet-review-rate-easy "Easy" meta 4 undo-grade))))
    (string-join rating-options "   ")))

(defun decklet-review-component-separator ()
  "Return the separator line for the review components."
  (when (> decklet-review--separator-width 0)
    (propertize (make-string decklet-review--separator-width ?─)
                'face 'decklet-review-separator-face)))

(defun decklet-review-component-linebreak ()
  "Return an empty component that is kept to force a blank line."
  "")

(defun decklet-review-component-space ()
  "Return a space.
Inside a component list it is kept only between two components that
returned something."
  " ")

(defun decklet-review-component-word ()
  "Return the current word for the review buffer."
  (propertize (plist-get decklet-review--render-card :word)
              'face 'decklet-review-word-face))

(defun decklet-review-component-hint ()
  "Return the current word's hint for the review buffer."
  (when-let* ((hint (plist-get decklet-review--render-card :hint)))
    (if decklet-review--state-display-hint
        (decklet-fill-text hint decklet-review-fill-column)
      (propertize decklet-review-hint-indicator 'face 'decklet-review-hint-indicator-face))))

(defun decklet-review-component-card-back-indicator ()
  "Return a card back indicator when the current card has a back."
  (when (plist-get decklet-review--render-card :back)
    (propertize decklet-review-card-back-indicator 'face 'decklet-review-card-back-indicator-face)))

;;; Buffer rendering

(defun decklet-review--buffer ()
  "Return the live Decklet review buffer, or nil."
  (cl-find-if (lambda (buffer)
                (with-current-buffer buffer
                  (derived-mode-p 'decklet-review-mode)))
              (buffer-list)))

(defun decklet-review--reset-ui-state ()
  "Reset UI state."
  (decklet-review--cancel-hint-timer)
  (setq decklet-review--state-display-hint
        (not (and decklet-review-hint-delay (> decklet-review-hint-delay 0)))))

(defun decklet-review--refresh-visible (&optional _window)
  "Refresh the review buffer if it is visible in a window."
  (when-let* ((buffer (and decklet-current-card-id (decklet-review--buffer))))
    (when (get-buffer-window buffer 'visible)
      (decklet-review--render-buffer t))))

(defun decklet-review--daily-goal-reached-p ()
  "Check if the daily review goal has been reached."
  (and decklet-review-daily-goal
       (> decklet-review-daily-goal 0)
       (>= (plist-get decklet-review--counter :reviewed)
           decklet-review-daily-goal)))

(defun decklet-review--cancel-hint-timer ()
  "Cancel `decklet-review--hint-timer'."
  (when decklet-review--hint-timer
    (cancel-timer decklet-review--hint-timer)
    (setq decklet-review--hint-timer nil)))

(defun decklet-review--start-hint-timer ()
  "Start `decklet-review--hint-timer'."
  (when (and (not decklet-review--state-display-hint)
             (not decklet-review--hint-timer)
             decklet-review-hint-delay
             (> decklet-review-hint-delay 0))
    (setq decklet-review--hint-timer
          (run-at-time decklet-review-hint-delay
                       nil
                       (lambda ()
                         (setq decklet-review--hint-timer nil
                               decklet-review--state-display-hint t)
                         (when (and decklet-current-card-id
                                    (decklet-review--buffer))
                           (decklet-review--render-buffer t)))))))

(defun decklet-review--render-buffer (&optional keep-position)
  "Render the review buffer.
When KEEP-POSITION is non-nil, preserve the window scroll and point."
  (when-let* ((buffer (decklet-review--buffer)))
    (with-current-buffer buffer
      (let* ((card (decklet-get-card decklet-current-card-id))
             ;; Render from the trail entry's pre-rating meta so revisiting a
             ;; rated card shows the intervals a replacement grade will use.
             (decklet-review--render-card
              (if-let* ((pre-meta (plist-get (decklet-review--current-entry)
                                             :pre-meta)))
                  (plist-put card :meta pre-meta)
                card))
             (window (get-buffer-window (current-buffer) 0))
             (saved-point (when (and keep-position window) (window-point window)))
             (saved-start (when (and keep-position window) (window-start window)))
             (render (lambda ()
                       (let ((inhibit-read-only t))
                         (erase-buffer)
                         (insert (decklet-review--render-components))))))
        ;; Render using the review window so centering uses its dimensions.
        (if window
            (with-selected-window window (funcall render))
          (funcall render))
        (if (plist-get decklet-review--render-card :hint)
            (decklet-review--start-hint-timer)
          (decklet-review--cancel-hint-timer))
        (if (and keep-position window)
            (progn
              (set-window-point window (min saved-point (point-max)))
              (set-window-start window saved-start t))
          (goto-char (point-min)))))))

;;; Trail and review flow

(defun decklet-review--current-entry ()
  "Return the trail entry at `decklet-review--cursor', or nil."
  (and decklet-review--cursor
       (nth decklet-review--cursor decklet-review--trail)))

(defun decklet-review--show-current ()
  "Display the card at `decklet-review--cursor' in the review buffer."
  (let ((card-id (plist-get (decklet-review--current-entry) :card-id)))
    (setq decklet-current-card-id card-id)
    (decklet-review--reset-ui-state)
    ;; Run the hook before rendering, so subscribers can prepare the card's
    ;; presentation.
    (decklet-run-hook-isolated 'decklet-review-next-card-hook)
    (decklet-review--render-buffer)))

(defun decklet-review--append-entry (card-id)
  "Append a trail entry for CARD-ID, move the cursor to it, and show it."
  ;; Save the card's state before grading so undo and re-rating later
  ;; still compute intervals from this starting point.
  (let ((entry (list :card-id card-id
                     :pre-meta (decklet-get-card-meta card-id)
                     :grade nil
                     :log-id nil)))
    (setq decklet-review--trail (append decklet-review--trail (list entry))
          decklet-review--cursor (1- (length decklet-review--trail)))
    (decklet-review--show-current)))

(defun decklet-review--pop-next-card-id ()
  "Return the next card id from the pending queue, refilling when needed."
  (let ((today (decklet-day-start-time)))
    ;; Rebuild the queue when a new review day starts so fresh limits apply.
    (when (and decklet-review--day
               (not (equal decklet-review--day today)))
      (setq decklet-review--queue nil))
    (unless decklet-review--queue
      (setq decklet-review--queue (funcall decklet-review--queue-function)
            decklet-review--day today))
    (pop decklet-review--queue)))

(defun decklet-review--drop-later-entries (card-id)
  "Void and remove entries for CARD-ID after `decklet-review--cursor'."
  ;; Only touch entries after cursor so earlier history and cursor stay put.
  ;; Later visits of CARD-ID came from the old rating and are now stale.
  (let* ((cell (nthcdr decklet-review--cursor decklet-review--trail))
         (discarded-ratings 0)
         (kept nil))
    (dolist (entry (cdr cell))
      (if (eql (plist-get entry :card-id) card-id)
          (when-let* ((log-id (plist-get entry :log-id)))
            (decklet-review-log-append-void log-id)
            (cl-incf discarded-ratings))
        (push entry kept)))
    (setcdr cell (nreverse kept))
    (when (> discarded-ratings 0)
      (message "Discarded %d later review%s of this card"
               discarded-ratings (if (= discarded-ratings 1) "" "s")))))

(defun decklet-review--nothing-due-message (queue-fn)
  "Return the message explaining why QUEUE-FN has no card on offer.
For the default queue, mention a spent daily limit and the wait until
the next due card, if any."
  (if (not (eq queue-fn #'decklet-queue-due-card-ids))
      "No more cards"
    (decklet-review--refresh-counter)
    (let* ((next-due (decklet-db--next-due-ts))
           (wait (and next-due
                      (format "next card in %s"
                              (decklet-review--format-interval
                               (decklet--timestamp-difference next-due (decklet--now)))))))
      (cond
       ((and (plist-get decklet-review--counter :limited) wait)
        (format "Daily limit reached; %s" wait))
       ((plist-get decklet-review--counter :limited)
        "Daily limit reached; the rest of the deck waits until tomorrow")
       (wait (format "Nothing due right now; %s" wait))
       (t "No words to review")))))

(defun decklet-review--finish-or-stay (reason)
  "End the review session with REASON, or stay on the current trail card."
  (decklet-review--cancel-hint-timer)
  (if (or (null decklet-review--trail)
          (condition-case nil
              (y-or-n-p (format "%s. Quit review? " reason))
            (quit nil)))
      (progn
        (decklet-review-quit)
        (message "%s" reason))
    (decklet-review--show-current)))

(defun decklet-review--step-forward ()
  "Advance to the next trail entry or pull the next due card, or quit."
  (if (and decklet-review--cursor
           (< (1+ decklet-review--cursor) (length decklet-review--trail)))
      (progn
        (cl-incf decklet-review--cursor)
        (decklet-review--show-current))
    (if-let* ((next-id (decklet-review--pop-next-card-id)))
        (decklet-review--append-entry next-id)
      (decklet-review--finish-or-stay
       (decklet-review--nothing-due-message decklet-review--queue-function)))))

(defun decklet-review--reset-session ()
  "Clear review session globals."
  (setq decklet-current-card-id nil
        decklet-review--queue-function nil
        decklet-review--trail nil
        decklet-review--cursor nil
        decklet-review--queue nil
        decklet-review--day nil))

(defun decklet-review--on-kill-buffer ()
  "Clear review session state when the review buffer is killed."
  (decklet-review--reset-session)
  (decklet-review--reset-ui-state)
  (decklet-run-hook-isolated 'decklet-review-quit-hook))

(defun decklet-review--handle-grade (grade)
  "Handle a GRADE input and move on to the next card."
  ;; Tell --on-cards-rated not to clear the queue for our own rating.
  (let* ((decklet-review--grading t)
         (entry (decklet-review--current-entry))
         (card-id (plist-get entry :card-id))
         (word (decklet-get-card-word card-id))
         (pre-meta (plist-get entry :pre-meta))
         (prior-grade (plist-get entry :grade))
         (prior-log-id (plist-get entry :log-id))
         (goal-was-reached (decklet-review--daily-goal-reached-p))
         (new-log-id (decklet-rate-card
                      card-id grade prior-grade pre-meta prior-log-id)))
    (setf (plist-get entry :grade) grade
          (plist-get entry :log-id) new-log-id)
    (decklet-review--drop-later-entries card-id)
    ;; A card re-rated during undo can still sit in the pending queue.
    (setq decklet-review--queue
          (seq-remove (lambda (id) (eql id card-id))
                      decklet-review--queue))
    (decklet-review--refresh-counter)
    (when (and (not goal-was-reached)
               (decklet-review--daily-goal-reached-p))
      (decklet-run-hook-isolated 'decklet-review-daily-goal-reached-hook))
    (message "Rated \"%s\" as (%s)" word
             (pcase grade (1 "Again") (2 "Hard") (3 "Good") (4 "Easy")))
    (decklet-review--step-forward)))

;;; Review commands

(defun decklet-review-rate-again ()
  "Rate the current word as `again'."
  (interactive nil decklet-review-mode)
  (decklet-review--handle-grade 1))

(defun decklet-review-rate-hard ()
  "Rate the current word as `hard'."
  (interactive nil decklet-review-mode)
  (decklet-review--handle-grade 2))

(defun decklet-review-rate-good ()
  "Rate the current word as `good'."
  (interactive nil decklet-review-mode)
  (decklet-review--handle-grade 3))

(defun decklet-review-rate-easy ()
  "Rate the current word as `easy'."
  (interactive nil decklet-review-mode)
  (decklet-review--handle-grade 4))

(defun decklet-review-undo ()
  "Go back to the previous card in the session trail."
  (interactive nil decklet-review-mode)
  (if (or (null decklet-review--cursor) (<= decklet-review--cursor 0))
      (message "Nothing to undo")
    (cl-decf decklet-review--cursor)
    (decklet-review--show-current)))

(defun decklet-review-next-card ()
  "Advance to the next card in the trail or queue."
  (interactive nil decklet-review-mode)
  (decklet-review--step-forward))

(defun decklet-review-redraw ()
  "Redraw the review buffer without rebuilding the queue or counters."
  (decklet-review--render-buffer))

(defun decklet-review-refresh ()
  "Refresh the review window."
  (interactive nil decklet-review-mode)
  (setq decklet-review--queue nil)
  (decklet-review--refresh-counter)
  (decklet-review--render-buffer))

(defun decklet-review-quit ()
  "Quit Decklet review."
  (interactive)
  (when-let* ((buffer (decklet-review--buffer)))
    (when (kill-buffer buffer)
      (message "Review session finished"))))

(defun decklet-review-set-word ()
  "Prompt to rename the current word."
  (interactive nil decklet-review-mode)
  (message "Updated \"%s\"" (decklet-prompt-set-word decklet-current-card-id)))

(defun decklet-review-set-tags ()
  "Edit the current review card's tags."
  (interactive nil decklet-review-mode)
  (decklet-prompt-set-tags decklet-current-card-id))

(defun decklet-review-set-hint ()
  "Prompt to update the current card's hint."
  (interactive nil decklet-review-mode)
  (message "Updated \"%s\"" (decklet-prompt-set-hint decklet-current-card-id)))

(defun decklet-review-delete-card ()
  "Delete the current card from the deck."
  (interactive nil decklet-review-mode)
  (let* ((card-id decklet-current-card-id)
         (word (decklet-get-card-word card-id)))
    (when (yes-or-no-p (format "Are you sure you want to delete \"%s\" from the deck? " word))
      (decklet-delete-card card-id)
      (message "Deleted \"%s\" from the deck." word))))

(defun decklet-review-show-card-back ()
  "Open the card back popup for the current word."
  (interactive nil decklet-review-mode)
  (decklet-show-card-back (decklet-get-card-word decklet-current-card-id)))

;;; Card lifecycle handlers

(defun decklet-review--sync-counter ()
  "Refresh counters and redraw when a review session buffer is open."
  (when (decklet-review--buffer)
    (decklet-review--refresh-counter)
    (decklet-review--refresh-visible)))

(defun decklet-review--invalidate-queue (&optional _events)
  "Drop pending cards and sync counters."
  (setq decklet-review--queue nil)
  (decklet-review--sync-counter))

(defun decklet-review--redraw-if-current (events)
  "Redraw the review buffer if the current card appears in EVENTS."
  (when (cl-some (lambda (ev) (eql (plist-get ev :card-id)
                                   decklet-current-card-id))
                 events)
    (decklet-review--refresh-visible)))

(defun decklet-review--drop-session-cards (events)
  "Drop cards in EVENTS from review session state and sync counters."
  (let* ((ids (mapcar (lambda (event) (plist-get event :card-id)) events))
         (current-dropped nil)
         (dropped-before 0)
         (kept nil)
         (idx 0))
    ;; Drop matching entries and count how many sat before cursor.
    (dolist (entry decklet-review--trail)
      (if (memql (plist-get entry :card-id) ids)
          (cond
           ((and decklet-review--cursor (= idx decklet-review--cursor))
            (setq current-dropped t))
           ((and decklet-review--cursor (< idx decklet-review--cursor))
            (cl-incf dropped-before)))
        (push entry kept))
      (cl-incf idx))
    (setq decklet-review--trail (nreverse kept)
          decklet-review--queue
          (seq-remove (lambda (id) (memql id ids))
                      decklet-review--queue))
    (when decklet-review--cursor
      (setq decklet-review--cursor (- decklet-review--cursor dropped-before)))
    (when current-dropped
      (decklet-review--cancel-hint-timer)
      (setq decklet-current-card-id nil))
    (if (and current-dropped (decklet-review--buffer))
        (progn
          (decklet-review--refresh-counter)
          ;; Show the entry that slid into cursor, or pull from the queue.  If
          ;; none is left, point cursor at the trail end and offer to quit.
          (cond
           ((< decklet-review--cursor (length decklet-review--trail))
            (decklet-review--show-current))
           ((when-let* ((next-id (decklet-review--pop-next-card-id)))
              (decklet-review--append-entry next-id)
              t))
           (t
            (setq decklet-review--cursor
                  (and decklet-review--trail
                       (1- (length decklet-review--trail))))
            (decklet-review--finish-or-stay
             (decklet-review--nothing-due-message
              decklet-review--queue-function)))))
      (decklet-review--sync-counter))))

(defun decklet-review--on-field-updated (events)
  "Sync queue on tag or added-date changes in EVENTS, or redraw if current."
  ;; Only tags and added-date can change `decklet-review-order' results.
  (if (cl-some (lambda (ev) (memq (plist-get ev :field) '(tags added-date)))
               events)
      (decklet-review--invalidate-queue)
    (decklet-review--redraw-if-current events)))

(defun decklet-review--on-cards-rated (_events)
  "Sync queue after ratings made outside the review UI."
  (unless decklet-review--grading
    (decklet-review--invalidate-queue)))

(add-hook 'decklet-cards-added-functions #'decklet-review--invalidate-queue)
(add-hook 'decklet-cards-unarchived-functions #'decklet-review--invalidate-queue)
(add-hook 'decklet-cards-renamed-functions #'decklet-review--redraw-if-current)
(add-hook 'decklet-cards-deleted-functions #'decklet-review--drop-session-cards)
(add-hook 'decklet-cards-archived-functions #'decklet-review--drop-session-cards)
(add-hook 'decklet-cards-field-updated-functions #'decklet-review--on-field-updated)
(add-hook 'decklet-cards-rated-functions #'decklet-review--on-cards-rated)

;;; Review mode setup

(defun decklet-review ()
  "Start a review session, restarting if one is already open."
  (interactive)
  (when-let* ((existing (decklet-review--buffer)))
    (kill-buffer existing))
  (let ((queue-fn decklet-review-queue-function))
    (decklet-with-db
      (let ((due-card-ids (funcall queue-fn)))
        (if (null due-card-ids)
            (message "%s" (decklet-review--nothing-due-message queue-fn))
          (decklet-review--reset-session)
          (setq decklet-review--queue due-card-ids
                decklet-review--day (decklet-day-start-time))
          (let ((buffer (get-buffer-create decklet-review-buffer-name))
                (started nil))
            (unwind-protect
                (progn
                  (with-current-buffer buffer
                    (decklet-review-mode))
                  (switch-to-buffer buffer)
                  (run-hooks 'decklet-review-start-hook)
                  (decklet-review--refresh-counter)
                  (decklet-review--step-forward)
                  (setq started t))
              (unless started
                (kill-buffer buffer)))))))))

;; Backup (see `decklet-backup-automatic')
(add-hook 'decklet-review-start-hook #'decklet-backup-session)
(add-hook 'decklet-review-quit-hook #'decklet-backup-session)

(defvar decklet-review-mode-map
  (define-keymap
    "1" #'decklet-review-rate-again
    "2" #'decklet-review-rate-hard
    "3" #'decklet-review-rate-good
    "4" #'decklet-review-rate-easy
    "q" #'decklet-review-quit
    "n" #'decklet-review-next-card
    "g" #'decklet-review-refresh
    "D" #'decklet-review-delete-card
    "e" #'decklet-review-set-word
    "H" #'decklet-review-set-hint
    "t" #'decklet-review-set-tags
    "u" #'decklet-review-undo
    "b" #'decklet-review-show-card-back
    "l" #'decklet-lookup
    "L" #'decklet-lookup-with-provider)
  "Keymap for `decklet-review-mode'.")

(define-derived-mode decklet-review-mode special-mode "Decklet-Review"
  "Major mode for reviewing vocabulary with FSRS algorithm."
  :interactive nil
  (decklet-register-session-buffer)
  (setq-local decklet-context-card-id-function
              (lambda () decklet-current-card-id))
  (setq decklet-review--queue-function decklet-review-queue-function)
  (buffer-disable-undo)
  (when decklet-review-hide-cursor
    (setq-local cursor-type nil)
    (when (boundp 'hl-line-mode)
      (hl-line-mode -1))
    (when (boundp 'global-hl-line-mode)
      (setq-local global-hl-line-mode nil)))
  (add-hook 'window-size-change-functions #'decklet-review--refresh-visible nil t)
  (add-hook 'text-scale-mode-hook #'decklet-review--refresh-visible nil t)
  (add-hook 'kill-buffer-hook #'decklet-review--on-kill-buffer nil t))

(provide 'decklet-review)
;;; decklet-review.el ends here
