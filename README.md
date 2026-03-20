# ClockGuard

A Clarity smart contract deployed on the Stacks blockchain that evaluates timelock-manager trustworthiness through execution punctuality tracking and parameter-change transparency logging. ClockGuard provides a decentralized reputation layer for timelock managers: every scheduled operation, every execution delta, and every configuration change is recorded on-chain so observers can audit a manager's reliability over time.

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Scoring Model](#scoring-model)
- [Contract Constants](#contract-constants)
- [Data Structures](#data-structures)
- [Contract Functions](#contract-functions)
  - [Manager Registration](#manager-registration)
  - [Delay Configuration and Transparency Logging](#delay-configuration-and-transparency-logging)
  - [Timelock Operations](#timelock-operations)
  - [Read-Only Queries](#read-only-queries)
  - [Admin Functions](#admin-functions)
- [Error Codes](#error-codes)
- [Installation](#installation)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
- [Architecture Notes](#architecture-notes)
- [License](#license)

---

## Overview

Timelock contracts are a standard governance primitive, but they give no signal about whether the manager operating them behaves predictably. A manager who consistently executes operations late, or silently changes configuration values, erodes the trust of token holders and protocol users without any on-chain record of that behavior.

ClockGuard closes this gap by:

1. Recording the block at which each operation was scheduled and the block at which it was actually executed.
2. Computing a per-manager **punctuality score** (0-1000) that rises with on-time executions and falls with late ones.
3. Writing every parameter change—including delay updates—to an auditable log with a rationale string.
4. Exposing read-only views that front-ends and governance dashboards can consume without requiring any transaction.

---

## Features

- **Permissionless registration** - Any principal can register as a timelock manager and begin scheduling operations immediately.
- **On-chain punctuality scoring** - Each execution updates a running score. On-time executions earn a bonus; late executions incur a capped penalty; expired operations (missed grace period) apply the maximum penalty.
- **Grace period enforcement** - Operations must be executed within a configurable grace period after the scheduled block. Operations that miss the window can be marked expired by anyone, keeping records accurate.
- **Full parameter-change audit log** - Every call to `set-manager-delay` or `log-param-change` appends an immutable record containing the block height, old value, new value, and a rationale string supplied by the manager.
- **Trust labels** - A read-only function maps the numeric score to a human-readable label: EXCELLENT, GOOD, FAIR, POOR, or CRITICAL.
- **Emergency controls** - The contract owner can forcibly cancel any pending operation and can reactivate deactivated managers.
- **Composable read-only API** - Punctuality percentage, average lateness, transparency score, and operation executability checks are all available without a transaction.

---

## Scoring Model

| Event | Score Effect |
|---|---|
| On-time or early execution | +10 (capped at 1000) |
| Late execution | -(2 x late-blocks), capped at -100 per execution |
| Operation expired (grace period missed) | -100 (maximum single penalty) |

A manager starts with a perfect score of **1000**. The score floor is **0**. Scores never exceed **1000**.

Trust labels derived from score:

| Score Range | Label |
|---|---|
| 900 - 1000 | EXCELLENT |
| 700 - 899 | GOOD |
| 500 - 699 | FAIR |
| 300 - 499 | POOR |
| 0 - 299 | CRITICAL |

---

## Contract Constants

| Constant | Value | Description |
|---|---|---|
| `MAX-SCORE` | 1000 | Upper bound for punctuality score |
| `LATENESS-PENALTY-PER-BLOCK` | 2 | Score points deducted per late block |
| `MAX-SINGLE-PENALTY` | 100 | Maximum penalty applied per execution event |
| `EARLY-BONUS` | 10 | Score points added for on-time or early execution |
| `MIN-DELAY` | 10 blocks | Minimum allowed operation delay |
| `MAX-DELAY` | 52560 blocks | Maximum allowed operation delay (~1 year at 10 min/block) |
| `GRACE-PERIOD` | 1440 blocks | Window after scheduled block before expiry (~10 days) |

---

## Data Structures

### `managers` map

Keyed by principal. Stores registration metadata.

| Field | Type | Description |
|---|---|---|
| `registered-at` | uint | Block height at registration |
| `active` | bool | Whether the manager is currently active |
| `display-name` | string-ascii 64 | Human-readable name |

### `manager-stats` map

Keyed by principal. Stores cumulative performance metrics.

| Field | Type | Description |
|---|---|---|
| `total-ops` | uint | Total operations scheduled |
| `executed-ops` | uint | Operations successfully executed |
| `cancelled-ops` | uint | Operations cancelled |
| `on-time-count` | uint | Executions that were on time or early |
| `late-count` | uint | Executions that were late, plus expired operations |
| `total-lateness-blocks` | uint | Sum of all late-block deltas |
| `score` | uint | Current punctuality score (0-1000) |
| `param-change-count` | uint | Number of logged parameter changes |

### `operations` map

Keyed by operation ID (uint). Stores the full lifecycle of each operation.

| Field | Type | Description |
|---|---|---|
| `manager` | principal | Manager who scheduled the operation |
| `description` | string-ascii 256 | Human-readable description |
| `scheduled-block` | uint | Block at which the operation was created |
| `execute-after` | uint | Earliest block at which execution is permitted |
| `executed-at` | uint | Block at which execution occurred (0 if not yet executed) |
| `cancelled-at` | uint | Block at which cancellation occurred (0 if not cancelled) |
| `status` | uint | 0=PENDING, 1=EXECUTED, 2=CANCELLED, 3=EXPIRED |
| `lateness` | uint | Number of blocks past the scheduled window at execution |

### `param-change-log` map

Keyed by `{ manager: principal, change-index: uint }`.

| Field | Type | Description |
|---|---|---|
| `block-height` | uint | Block at which the change was logged |
| `param-name` | string-ascii 64 | Name of the changed parameter |
| `old-value` | string-ascii 128 | Previous value |
| `new-value` | string-ascii 128 | Updated value |
| `rationale` | string-ascii 256 | Manager-supplied justification |

### `manager-delay` map

Keyed by principal. Stores the current execution delay (in blocks) configured by each manager.

---

## Contract Functions

### Manager Registration

---

#### `register-manager`

```
(register-manager (display-name (string-ascii 64)))
```

Registers the transaction sender as a new timelock manager. Any principal may call this function. The manager is initialized with a score of 1000 and the minimum delay.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `display-name` | string-ascii 64 | A non-empty display name for the manager |

**Returns** `(ok true)` on success.

**Errors** `ERR-ALREADY-REGISTERED` if the caller is already registered. `ERR-INVALID-PARAM` if `display-name` is empty.

---

#### `deactivate-manager`

```
(deactivate-manager (mgr principal))
```

Marks a manager as inactive. Can be called by the manager themselves or by the contract owner. Inactive managers cannot schedule or execute operations.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `mgr` | principal | The manager to deactivate |

**Returns** `(ok true)` on success.

**Errors** `ERR-NOT-AUTHORIZED` if caller is neither the target manager nor the contract owner. `ERR-NOT-REGISTERED` if the manager does not exist.

---

#### `reactivate-manager`

```
(reactivate-manager (mgr principal))
```

Reactivates a previously deactivated manager. Restricted to the contract owner.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `mgr` | principal | The manager to reactivate |

**Returns** `(ok true)` on success.

**Errors** `ERR-NOT-OWNER` if caller is not the contract owner. `ERR-NOT-REGISTERED` if the manager does not exist.

---

### Delay Configuration and Transparency Logging

---

#### `set-manager-delay`

```
(set-manager-delay (new-delay uint) (rationale (string-ascii 256)))
```

Updates the caller's operation execution delay and appends an entry to the parameter-change log. The rationale is stored on-chain so observers can evaluate why a delay was changed.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `new-delay` | uint | New delay in blocks. Must be between `MIN-DELAY` (10) and `MAX-DELAY` (52560) inclusive |
| `rationale` | string-ascii 256 | Explanation for the change |

**Returns** `(ok new-delay)` on success.

**Errors** `ERR-NOT-REGISTERED` if the caller is not an active manager. `ERR-INVALID-DELAY` if `new-delay` is outside the permitted range.

---

#### `log-param-change`

```
(log-param-change
  (param-name  (string-ascii 64))
  (old-value   (string-ascii 128))
  (new-value   (string-ascii 128))
  (rationale   (string-ascii 256)))
```

Appends an arbitrary parameter change to the manager's transparency log. Use this to record configuration changes that live outside ClockGuard (e.g., governance thresholds, multisig quorum changes) so the full history of a manager's behavior is auditable in one place.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `param-name` | string-ascii 64 | Name of the parameter being changed (must be non-empty) |
| `old-value` | string-ascii 128 | Previous value as a string |
| `new-value` | string-ascii 128 | New value as a string |
| `rationale` | string-ascii 256 | Explanation for the change |

**Returns** `(ok change-index)` where `change-index` is the zero-based index of the newly logged entry.

**Errors** `ERR-NOT-REGISTERED` if caller is not an active manager. `ERR-INVALID-PARAM` if `param-name` is empty.

---

### Timelock Operations

---

#### `schedule-operation`

```
(schedule-operation (description (string-ascii 256)))
```

Schedules a new timelock operation for the calling manager. The operation becomes executable after `execute-after = stacks-block-height + manager-delay` blocks. Increments the global operation nonce and updates the manager's total operation count.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `description` | string-ascii 256 | A non-empty description of the operation (must be non-empty) |

**Returns** `(ok op-id)` where `op-id` is the unique identifier for the new operation.

**Errors** `ERR-NOT-REGISTERED` if caller is not an active manager. `ERR-INVALID-PARAM` if `description` is empty.

---

#### `execute-operation`

```
(execute-operation (op-id uint))
```

Executes a scheduled operation. The caller must be the manager who originally scheduled it. Execution is only permitted after `execute-after` and before `execute-after + GRACE-PERIOD`. The manager's punctuality score is updated based on how many blocks past the scheduled window the execution occurred.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `op-id` | uint | The ID of the operation to execute |

**Returns** `(ok new-score)` containing the manager's updated punctuality score.

**Errors**

| Error | Condition |
|---|---|
| `ERR-NOT-REGISTERED` | Caller is not an active manager |
| `ERR-OPERATION-NOT-FOUND` | No operation exists with the given ID |
| `ERR-NOT-AUTHORIZED` | Caller is not the manager who scheduled the operation |
| `ERR-ALREADY-EXECUTED` | Operation has already been executed |
| `ERR-ALREADY-CANCELLED` | Operation has been cancelled |
| `ERR-TOO-EARLY` | Current block is before `execute-after` |
| `ERR-GRACE-PERIOD-PASSED` | Current block is past `execute-after + GRACE-PERIOD` |

---

#### `cancel-operation`

```
(cancel-operation (op-id uint))
```

Cancels a pending operation. Can be called by the manager who scheduled it or by the contract owner. Increments the manager's cancelled operation count. Does not affect the punctuality score.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `op-id` | uint | The ID of the operation to cancel |

**Returns** `(ok true)` on success.

**Errors** `ERR-OPERATION-NOT-FOUND`, `ERR-NOT-AUTHORIZED`, `ERR-ALREADY-EXECUTED`, `ERR-ALREADY-CANCELLED`.

---

#### `expire-operation`

```
(expire-operation (op-id uint))
```

Marks a pending operation as expired when the grace period has elapsed. Anyone may call this function to keep the ledger accurate. Applying expired status triggers the maximum score penalty against the responsible manager.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `op-id` | uint | The ID of the operation to expire |

**Returns** `(ok true)` on success.

**Errors** `ERR-OPERATION-NOT-FOUND`. `ERR-ALREADY-EXECUTED` if the operation is not in pending status. `ERR-TOO-EARLY` if the grace period has not yet elapsed.

---

### Read-Only Queries

---

#### `get-manager`

```
(get-manager (mgr principal))
```

Returns the full manager registration record, or `none` if the principal is not registered.

---

#### `get-manager-stats`

```
(get-manager-stats (mgr principal))
```

Returns the complete statistics map for a manager including score, execution counts, lateness totals, and parameter-change count. Returns `none` if not registered.

---

#### `get-manager-delay`

```
(get-manager-delay (mgr principal))
```

Returns the manager's currently configured execution delay in blocks. Returns the minimum delay (`MIN-DELAY`) if none has been explicitly set.

---

#### `get-operation`

```
(get-operation (op-id uint))
```

Returns the full operation record for the given ID, or `none` if the ID does not exist.

---

#### `get-operation-count`

```
(get-operation-count)
```

Returns the current value of the global operation nonce, which equals the total number of operations ever scheduled across all managers.

---

#### `get-param-change`

```
(get-param-change (mgr principal) (change-index uint))
```

Returns a specific parameter-change log entry by manager and zero-based index, or `none` if the entry does not exist.

---

#### `get-punctuality-pct`

```
(get-punctuality-pct (mgr principal))
```

Returns `(some pct)` where `pct` is the integer percentage of executed operations that were on time (0-100). Returns `none` if the manager has never executed an operation.

---

#### `get-trust-label`

```
(get-trust-label (mgr principal))
```

Returns `(some label)` where `label` is one of `"EXCELLENT"`, `"GOOD"`, `"FAIR"`, `"POOR"`, or `"CRITICAL"` based on the manager's current score. Returns `none` if the manager is not registered.

---

#### `get-avg-lateness`

```
(get-avg-lateness (mgr principal))
```

Returns `(some avg-blocks)` representing the average number of blocks past the scheduled window across all late executions. Returns `none` if the manager has no recorded late executions.

---

#### `is-operation-executable`

```
(is-operation-executable (op-id uint))
```

Returns `true` if the operation is pending, the current block is at or past `execute-after`, and the current block is at or before `execute-after + GRACE-PERIOD`. Returns `false` otherwise, including if the operation does not exist.

---

#### `get-transparency-score`

```
(get-transparency-score (mgr principal))
```

Returns `(some count)` where `count` is the total number of parameter changes the manager has logged. A higher count indicates a more transparent operational history. Returns `none` if the manager is not registered.

---

#### `get-current-block`

```
(get-current-block)
```

Returns the current Stacks block height. Useful for front-end applications that need a trusted on-chain reference without relying on client-side block height.

---

### Admin Functions

---

#### `emergency-cancel`

```
(emergency-cancel (op-id uint))
```

Allows the contract owner to forcibly cancel any pending operation regardless of which manager scheduled it. Intended for emergency use only. Does not apply a score penalty to the manager.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `op-id` | uint | The ID of the operation to cancel |

**Returns** `(ok true)` on success.

**Errors** `ERR-NOT-OWNER` if caller is not the contract owner. `ERR-OPERATION-NOT-FOUND`, `ERR-ALREADY-EXECUTED`, `ERR-ALREADY-CANCELLED`.

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| u100 | `ERR-NOT-OWNER` | Caller is not the contract owner |
| u101 | `ERR-NOT-AUTHORIZED` | Caller lacks permission for the requested action |
| u102 | `ERR-ALREADY-REGISTERED` | Principal is already registered as a manager |
| u103 | `ERR-NOT-REGISTERED` | Principal is not registered or is inactive |
| u104 | `ERR-OPERATION-NOT-FOUND` | No operation exists with the given ID |
| u105 | `ERR-ALREADY-EXECUTED` | Operation has already been executed |
| u106 | `ERR-ALREADY-CANCELLED` | Operation has already been cancelled |
| u107 | `ERR-TOO-EARLY` | Current block is before the permitted execution block |
| u108 | `ERR-INVALID-DELAY` | Delay is outside the allowed range |
| u109 | `ERR-INVALID-PARAM` | A required string parameter was empty or invalid |
| u110 | `ERR-OPERATION-PENDING` | Operation is still pending (reserved for future use) |
| u111 | `ERR-GRACE-PERIOD-PASSED` | Execution attempted after the grace period expired |
| u112 | `ERR-ZERO-ADDRESS` | Reserved for zero-address checks |
| u113 | `ERR-DUPLICATE-OPERATION` | Reserved for duplicate operation prevention |

---

## Installation

ClockGuard uses [Clarinet](https://github.com/hirosystems/clarinet) for local development, testing, and deployment.

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet#installation) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (optional, for front-end integration tooling)
- [Stacks CLI](https://docs.hiro.so/stacks-cli) (optional, for mainnet/testnet deployment via CLI)

### Clone and Initialize

```bash
git clone https://github.com/your-org/clockguard.git
cd clockguard
```

If you are starting from scratch in an existing Clarinet project, add the contract:

```bash
clarinet contract new clockguard
```

Then replace the generated file at `contracts/clockguard.clar` with the ClockGuard source.

### Project Structure

```
clockguard/
├── Clarinet.toml
├── contracts/
│   └── clockguard.clar
├── tests/
│   └── clockguard.test.ts
└── settings/
    ├── Devnet.toml
    ├── Testnet.toml
    └── Mainnet.toml
```

---

## Running Tests

Clarinet ships with a built-in test runner powered by Deno. Unit tests are written in TypeScript using the `@stacks/transactions` and Clarinet SDK.

### Check the contract for syntax errors

```bash
clarinet check
```

### Run the full test suite

```bash
clarinet test
```

### Launch an interactive REPL

The REPL is useful for manually calling functions and inspecting state during development.

```bash
clarinet console
```

Example REPL session:

```clarity
;; Register as a manager
(contract-call? .clockguard register-manager "alice-timelock")

;; Schedule an operation
(contract-call? .clockguard schedule-operation "Upgrade proxy implementation to v2")

;; Check the operation
(contract-call? .clockguard get-operation u1)

;; Check trust label
(contract-call? .clockguard get-trust-label tx-sender)
```

---

## Deployment

### Devnet (local)

Start a local Stacks devnet with a pre-deployed instance of the contract:

```bash
clarinet devnet start
```

Clarinet will deploy all contracts listed in `Clarinet.toml` automatically. The contract owner will be the deployer address configured in `settings/Devnet.toml`.

### Testnet

1. Ensure you have a funded testnet account. You can obtain testnet STX from the [Stacks Testnet Faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

2. Add your deployer mnemonic to `settings/Testnet.toml`:

```toml
[accounts.deployer]
mnemonic = "your twenty four word mnemonic phrase here ..."
```

3. Deploy using Clarinet:

```bash
clarinet deployments apply --testnet
```

4. Verify the deployment on the [Stacks Testnet Explorer](https://explorer.hiro.so/?chain=testnet) by searching for your deployer address.

### Mainnet

1. Add your mainnet deployer mnemonic to `settings/Mainnet.toml`. Ensure the account holds sufficient STX to cover transaction fees.

2. Generate a deployment plan and review it before broadcasting:

```bash
clarinet deployments generate --mainnet
```

3. Apply the deployment:

```bash
clarinet deployments apply --mainnet
```

4. Confirm the contract on the [Stacks Explorer](https://explorer.hiro.so/).

### Post-Deployment Verification

After deployment, verify the contract is functioning correctly by calling a read-only function:

```bash
stacks-cli call-read-only \
  --contract-address <DEPLOYER_ADDRESS> \
  --contract-name clockguard \
  --function-name get-current-block \
  --network mainnet
```

---

## Architecture Notes

**Score initialization** - A manager's score is set to `MAX-SCORE` (1000) on first interaction with `get-manager-stats-or-default`, which means a manager who schedules their first operation before any stats record exists will start from a perfect score.

**Contract owner immutability** - `CONTRACT-OWNER` is bound to `tx-sender` at deploy time and cannot be changed. The deploying address permanently holds owner-level privileges. Plan your deployment account accordingly.

**Operation IDs are monotonic** - Operation IDs are derived from a global nonce that only increments. IDs are never reused.

**Transparency log values** - The `set-manager-delay` function stores the literal strings `"previous"` and `"updated"` for `old-value` and `new-value` respectively, rather than the numeric block values, due to the string type constraint of the log schema. Use `log-param-change` directly if you need to record the exact numeric values as strings.

**Grace period and expiry** - Expiry is not automatic. A pending operation that has passed its grace period will remain in `STATUS-PENDING` until `expire-operation` is called. Front-ends and monitoring tools should call `expire-operation` for stale operations to maintain accurate on-chain statistics.

**No cross-contract calls** - ClockGuard is a standalone reputation and audit ledger. It does not execute the operations it tracks. Integrating systems are responsible for calling ClockGuard's tracking functions at the appropriate points in their own execution flow.

---

## License

This project is released under the MIT License. See `LICENSE` for details.