;; ClockGuard
;; Evaluates timelock-manager trustworthiness through execution punctuality
;; and parameter-change transparency.
;;
;; Each timelock operation has a scheduled execution block and an actual
;; execution block. ClockGuard tracks the delta, maintains a running
;; punctuality score per manager, and logs every parameter change so
;; observers can audit transparency over time.

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-OWNER             (err u100))
(define-constant ERR-NOT-AUTHORIZED        (err u101))
(define-constant ERR-ALREADY-REGISTERED   (err u102))
(define-constant ERR-NOT-REGISTERED       (err u103))
(define-constant ERR-OPERATION-NOT-FOUND  (err u104))
(define-constant ERR-ALREADY-EXECUTED     (err u105))
(define-constant ERR-ALREADY-CANCELLED    (err u106))
(define-constant ERR-TOO-EARLY            (err u107))
(define-constant ERR-INVALID-DELAY        (err u108))
(define-constant ERR-INVALID-PARAM        (err u109))
(define-constant ERR-OPERATION-PENDING    (err u110))
(define-constant ERR-GRACE-PERIOD-PASSED  (err u111))
(define-constant ERR-ZERO-ADDRESS         (err u112))
(define-constant ERR-DUPLICATE-OPERATION  (err u113))

;; Scoring constants
;; Max punctuality score a manager can hold (1000 = perfect)
(define-constant MAX-SCORE u1000)
;; Penalty per block of lateness (capped per execution)
(define-constant LATENESS-PENALTY-PER-BLOCK u2)
;; Maximum penalty applied for a single late execution
(define-constant MAX-SINGLE-PENALTY u100)
;; Bonus for on-time or early execution
(define-constant EARLY-BONUS u10)
;; Minimum delay (blocks) a manager must set for any operation
(define-constant MIN-DELAY u10)
;; Maximum delay (blocks) allowed
(define-constant MAX-DELAY u52560) ;; ~1 year at ~10 min/block
;; Grace period after scheduled block before an operation is considered expired
(define-constant GRACE-PERIOD u1440) ;; ~10 days

;; Operation statuses (stored as uint)
(define-constant STATUS-PENDING   u0)
(define-constant STATUS-EXECUTED  u1)
(define-constant STATUS-CANCELLED u2)
(define-constant STATUS-EXPIRED   u3)

;; ---------------------------------------------------------------------------
;; Data maps and variables
;; ---------------------------------------------------------------------------

;; Global operation counter
(define-data-var operation-nonce uint u0)

;; Registered managers
;; principal -> { registered-at: uint, active: bool, display-name: (string-ascii 64) }
(define-map managers
  principal
  { registered-at: uint
  , active: bool
  , display-name: (string-ascii 64) })

;; Per-manager statistics
;; principal -> { total-ops, executed-ops, cancelled-ops,
;;                on-time-count, late-count,
;;                total-lateness-blocks, score,
;;                param-change-count }
(define-map manager-stats
  principal
  { total-ops: uint
  , executed-ops: uint
  , cancelled-ops: uint
  , on-time-count: uint
  , late-count: uint
  , total-lateness-blocks: uint
  , score: uint
  , param-change-count: uint })

;; Timelock operations
;; operation-id (uint) -> operation record
(define-map operations
  uint
  { manager: principal
  , description: (string-ascii 256)
  , scheduled-block: uint
  , execute-after: uint
  , executed-at: uint
  , cancelled-at: uint
  , status: uint
  , lateness: uint
  })

;; Parameter-change log
;; Each entry keyed by (manager, change-index)
(define-map param-change-log
  { manager: principal, change-index: uint }
  { block-height: uint
  , param-name: (string-ascii 64)
  , old-value: (string-ascii 128)
  , new-value: (string-ascii 128)
  , rationale: (string-ascii 256) })

;; Manager delay configuration
;; principal -> current delay in blocks
(define-map manager-delay
  principal
  uint)

;; ---------------------------------------------------------------------------
;; Private helpers
;; ---------------------------------------------------------------------------

(define-private (get-manager-stats-or-default (mgr principal))
  (default-to
    { total-ops: u0
    , executed-ops: u0
    , cancelled-ops: u0
    , on-time-count: u0
    , late-count: u0
    , total-lateness-blocks: u0
    , score: MAX-SCORE
    , param-change-count: u0 }
    (map-get? manager-stats mgr)))

(define-private (is-manager-active (mgr principal))
  (match (map-get? managers mgr)
    info (get active info)
    false))

(define-private (get-delay-or-default (mgr principal))
  (default-to MIN-DELAY (map-get? manager-delay mgr)))

;; Compute the punctuality penalty for a given number of late blocks.
(define-private (compute-penalty (late-blocks uint))
  (let ((raw (* late-blocks LATENESS-PENALTY-PER-BLOCK)))
    (if (> raw MAX-SINGLE-PENALTY)
      MAX-SINGLE-PENALTY
      raw)))

;; Apply a score change, clamping between 0 and MAX-SCORE.
(define-private (apply-score-delta (current-score uint) (bonus uint) (penalty uint))
  (let ((after-bonus (+ current-score bonus)))
    (let ((capped-bonus (if (> after-bonus MAX-SCORE) MAX-SCORE after-bonus)))
      (if (> penalty capped-bonus)
        u0
        (- capped-bonus penalty)))))

;; ---------------------------------------------------------------------------
;; Manager registration
;; ---------------------------------------------------------------------------

;; Register a new timelock manager. Any principal may self-register.
(define-public (register-manager (display-name (string-ascii 64)))
  (begin
    (asserts! (not (is-some (map-get? managers tx-sender))) ERR-ALREADY-REGISTERED)
    (asserts! (> (len display-name) u0) ERR-INVALID-PARAM)
    (map-set managers tx-sender
      { registered-at: stacks-block-height
      , active: true
      , display-name: display-name })
    (map-set manager-stats tx-sender (get-manager-stats-or-default tx-sender))
    (map-set manager-delay tx-sender MIN-DELAY)
    (ok true)))

;; Deactivate a manager (self only, or contract owner).
(define-public (deactivate-manager (mgr principal))
  (begin
    (asserts! (or (is-eq tx-sender mgr) (is-eq tx-sender CONTRACT-OWNER))
              ERR-NOT-AUTHORIZED)
    (asserts! (is-some (map-get? managers mgr)) ERR-NOT-REGISTERED)
    (match (map-get? managers mgr)
      info (map-set managers mgr (merge info { active: false }))
      false)
    (ok true)))

;; Reactivate a previously deactivated manager (owner only).
(define-public (reactivate-manager (mgr principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (is-some (map-get? managers mgr)) ERR-NOT-REGISTERED)
    (match (map-get? managers mgr)
      info (map-set managers mgr (merge info { active: true }))
      false)
    (ok true)))

;; ---------------------------------------------------------------------------
;; Manager delay configuration with transparency logging
;; ---------------------------------------------------------------------------

;; Update the execution delay. Logs the change for transparency auditing.
(define-public (set-manager-delay
    (new-delay uint)
    (rationale (string-ascii 256)))
  (begin
    (asserts! (is-manager-active tx-sender) ERR-NOT-REGISTERED)
    (asserts! (>= new-delay MIN-DELAY) ERR-INVALID-DELAY)
    (asserts! (<= new-delay MAX-DELAY) ERR-INVALID-DELAY)
    (let ((stats (get-manager-stats-or-default tx-sender))
          (idx   (get param-change-count stats)))
      (map-set param-change-log
        { manager: tx-sender, change-index: idx }
        { block-height: stacks-block-height
        , param-name: "execution-delay"
        , old-value: "previous"
        , new-value: "updated"
        , rationale: rationale })
      (map-set manager-delay tx-sender new-delay)
      (map-set manager-stats tx-sender
        (merge stats { param-change-count: (+ idx u1) }))
      (ok new-delay))))

;; Log an arbitrary parameter change for full transparency.
(define-public (log-param-change
    (param-name  (string-ascii 64))
    (old-value   (string-ascii 128))
    (new-value   (string-ascii 128))
    (rationale   (string-ascii 256)))
  (begin
    (asserts! (is-manager-active tx-sender) ERR-NOT-REGISTERED)
    (asserts! (> (len param-name) u0) ERR-INVALID-PARAM)
    (let ((stats (get-manager-stats-or-default tx-sender))
          (idx   (get param-change-count stats)))
      (map-set param-change-log
        { manager: tx-sender, change-index: idx }
        { block-height: stacks-block-height
        , param-name: param-name
        , old-value: old-value
        , new-value: new-value
        , rationale: rationale })
      (map-set manager-stats tx-sender
        (merge stats { param-change-count: (+ idx u1) }))
      (ok idx))))

;; ---------------------------------------------------------------------------
;; Timelock operations
;; ---------------------------------------------------------------------------

;; Schedule a new timelock operation. Returns the operation-id.
(define-public (schedule-operation (description (string-ascii 256)))
  (begin
    (asserts! (is-manager-active tx-sender) ERR-NOT-REGISTERED)
    (asserts! (> (len description) u0) ERR-INVALID-PARAM)
    (let ((op-id      (+ (var-get operation-nonce) u1))
          (delay      (get-delay-or-default tx-sender))
          (exec-after (+ stacks-block-height delay))
          (stats      (get-manager-stats-or-default tx-sender)))
      (var-set operation-nonce op-id)
      (map-set operations op-id
        { manager: tx-sender
        , description: description
        , scheduled-block: stacks-block-height
        , execute-after: exec-after
        , executed-at: u0
        , cancelled-at: u0
        , status: STATUS-PENDING
        , lateness: u0 })
      (map-set manager-stats tx-sender
        (merge stats { total-ops: (+ (get total-ops stats) u1) }))
      (ok op-id))))

;; Execute a scheduled operation.
;; The caller must be the manager who scheduled it.
(define-public (execute-operation (op-id uint))
  (begin
    (asserts! (is-manager-active tx-sender) ERR-NOT-REGISTERED)
    (match (map-get? operations op-id)
      op
      (begin
        (asserts! (is-eq tx-sender (get manager op)) ERR-NOT-AUTHORIZED)
        (asserts! (is-eq (get status op) STATUS-PENDING)
                  (if (is-eq (get status op) STATUS-EXECUTED)
                    ERR-ALREADY-EXECUTED
                    ERR-ALREADY-CANCELLED))
        (asserts! (>= stacks-block-height (get execute-after op)) ERR-TOO-EARLY)
        (asserts! (<= stacks-block-height
                      (+ (get execute-after op) GRACE-PERIOD))
                  ERR-GRACE-PERIOD-PASSED)
        (let ((stats     (get-manager-stats-or-default tx-sender))
              (late-by   (if (> stacks-block-height (get execute-after op))
                           (- stacks-block-height (get execute-after op))
                           u0))
              (is-late   (> late-by u0))
              (penalty   (if is-late (compute-penalty late-by) u0))
              (bonus     (if is-late u0 EARLY-BONUS))
              (new-score (apply-score-delta (get score stats) bonus penalty)))
          (map-set operations op-id
            (merge op
              { executed-at: stacks-block-height
              , status: STATUS-EXECUTED
              , lateness: late-by }))
          (map-set manager-stats tx-sender
            (merge stats
              { executed-ops:          (+ (get executed-ops stats) u1)
              , on-time-count:         (if is-late
                                         (get on-time-count stats)
                                         (+ (get on-time-count stats) u1))
              , late-count:            (if is-late
                                         (+ (get late-count stats) u1)
                                         (get late-count stats))
              , total-lateness-blocks: (+ (get total-lateness-blocks stats) late-by)
              , score:                 new-score }))
          (ok new-score)))
      ERR-OPERATION-NOT-FOUND)))

;; Cancel a pending operation.
;; The caller must be the manager who scheduled it or the contract owner.
(define-public (cancel-operation (op-id uint))
  (begin
    (match (map-get? operations op-id)
      op
      (begin
        (asserts! (or (is-eq tx-sender (get manager op))
                      (is-eq tx-sender CONTRACT-OWNER))
                  ERR-NOT-AUTHORIZED)
        (asserts! (is-eq (get status op) STATUS-PENDING)
                  (if (is-eq (get status op) STATUS-EXECUTED)
                    ERR-ALREADY-EXECUTED
                    ERR-ALREADY-CANCELLED))
        (let ((mgr   (get manager op))
              (stats (get-manager-stats-or-default (get manager op))))
          (map-set operations op-id
            (merge op
              { cancelled-at: stacks-block-height
              , status: STATUS-CANCELLED }))
          (map-set manager-stats mgr
            (merge stats
              { cancelled-ops: (+ (get cancelled-ops stats) u1) }))
          (ok true)))
      ERR-OPERATION-NOT-FOUND)))

;; Mark an operation as expired if the grace period has passed.
;; Anyone can call this to keep records accurate.
(define-public (expire-operation (op-id uint))
  (begin
    (match (map-get? operations op-id)
      op
      (begin
        (asserts! (is-eq (get status op) STATUS-PENDING) ERR-ALREADY-EXECUTED)
        (asserts! (> stacks-block-height
                     (+ (get execute-after op) GRACE-PERIOD))
                  ERR-TOO-EARLY)
        (let ((mgr       (get manager op))
              (stats     (get-manager-stats-or-default (get manager op)))
              (new-score (apply-score-delta (get score stats) u0 MAX-SINGLE-PENALTY)))
          (map-set operations op-id
            (merge op { status: STATUS-EXPIRED }))
          (map-set manager-stats mgr
            (merge stats
              { late-count: (+ (get late-count stats) u1)
              , score:      new-score }))
          (ok true)))
      ERR-OPERATION-NOT-FOUND)))

;; ---------------------------------------------------------------------------
;; Read-only queries
;; ---------------------------------------------------------------------------

;; Get full manager record.
(define-read-only (get-manager (mgr principal))
  (map-get? managers mgr))

;; Get manager statistics and trustworthiness score.
(define-read-only (get-manager-stats (mgr principal))
  (map-get? manager-stats mgr))

;; Get the current configured delay for a manager.
(define-read-only (get-manager-delay (mgr principal))
  (get-delay-or-default mgr))

;; Get a specific operation.
(define-read-only (get-operation (op-id uint))
  (map-get? operations op-id))

;; Get the current operation nonce (= total operations ever scheduled).
(define-read-only (get-operation-count)
  (var-get operation-nonce))

;; Get a logged parameter change by manager and index.
(define-read-only (get-param-change (mgr principal) (change-index uint))
  (map-get? param-change-log { manager: mgr, change-index: change-index }))

;; Compute the punctuality percentage for a manager (0-100).
;; Returns none if the manager has never executed an operation.
(define-read-only (get-punctuality-pct (mgr principal))
  (match (map-get? manager-stats mgr)
    stats
    (let ((exec (get executed-ops stats)))
      (if (is-eq exec u0)
        none
        (some (/ (* (get on-time-count stats) u100) exec))))
    none))

;; Compute a trust rating label based on score.
;; Returns one of: "EXCELLENT", "GOOD", "FAIR", "POOR", "CRITICAL"
(define-read-only (get-trust-label (mgr principal))
  (match (map-get? manager-stats mgr)
    stats
    (let ((s (get score stats)))
      (some
        (if (>= s u900) "EXCELLENT"
          (if (>= s u700) "GOOD"
            (if (>= s u500) "FAIR"
              (if (>= s u300) "POOR"
                "CRITICAL"))))))
    none))

;; Compute average lateness in blocks for a manager.
;; Returns none if no late executions exist.
(define-read-only (get-avg-lateness (mgr principal))
  (match (map-get? manager-stats mgr)
    stats
    (let ((late (get late-count stats)))
      (if (is-eq late u0)
        none
        (some (/ (get total-lateness-blocks stats) late))))
    none))

;; Check whether an operation is currently executable
;; (pending, past execute-after, within grace period).
(define-read-only (is-operation-executable (op-id uint))
  (match (map-get? operations op-id)
    op
    (and
      (is-eq (get status op) STATUS-PENDING)
      (>= stacks-block-height (get execute-after op))
      (<= stacks-block-height (+ (get execute-after op) GRACE-PERIOD)))
    false))

;; Return the number of parameter changes logged for a manager.
(define-read-only (get-transparency-score (mgr principal))
  (match (map-get? manager-stats mgr)
    stats (some (get param-change-count stats))
    none))

;; Return current Stacks block height (useful for front-ends).
(define-read-only (get-current-block)
  stacks-block-height)

;; ---------------------------------------------------------------------------
;; Admin functions
;; ---------------------------------------------------------------------------

;; Allow the contract owner to forcibly cancel any pending operation
;; (emergency use only).
(define-public (emergency-cancel (op-id uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (match (map-get? operations op-id)
      op
      (begin
        (asserts! (is-eq (get status op) STATUS-PENDING)
                  (if (is-eq (get status op) STATUS-EXECUTED)
                    ERR-ALREADY-EXECUTED
                    ERR-ALREADY-CANCELLED))
        (map-set operations op-id
          (merge op
            { cancelled-at: stacks-block-height
            , status: STATUS-CANCELLED }))
        (ok true))
      ERR-OPERATION-NOT-FOUND)))
