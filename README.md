# Modular Escrow Protocol

`Modular Escrow Protocol` is a Solidity milestone-escrow implementation built with Foundry, designed to enforce explicit state transitions, bounded accounting, and role-scoped dispute handling across ETH and ERC20 payment flows.

## Features

- Milestone-based escrow with immutable milestone configuration at deployment.
- Dual asset support: native ETH (`token = address(0)`) and ERC20 (`SafeERC20`).
- Optional arbiter-controlled dispute resolution per milestone.
- Deadline-based contractor release path (`releaseAfterDeadline`).
- Pull-based settlement via `withdrawable` balances and explicit `withdraw()`.
- Non-upgradeable, immutable role and token configuration.

## Architecture Overview

## Architecture Diagram

The following diagram summarizes the core interaction model and invariant:

![Escrow Architecture](diagrams/escrow-architecture.png)

Core invariant:
`totalAllocated <= fundedAmount`

### Roles

- `client`: funds escrow, releases milestones, cancels before funding.
- `contractor`: receives allocations, raises disputes, releases after deadline.
- `arbiter`: resolves disputed milestones (optional, may be zero address if disputes are disabled).

### State Machine

- `Unfunded` -> `Active` on successful full funding.
- `Active` -> `Disputed` when a pending milestone dispute is raised.
- `Disputed` -> `Active` or `Completed` after dispute resolution.
- `Active` -> `Completed` when all milestones are finalized.
- `Unfunded` -> `Cancelled` via client cancellation before funding.

### Core Invariant

- `totalAllocated <= fundedAmount`
- Enforced in allocation logic to preserve withdrawal solvency.

### Milestone Model

- Each milestone stores `amount`, `dueDate`, and status.
- Milestone status progression is guarded (`Pending`, `Released`, `Disputed`, `Resolved`).
- `finalizedCount` provides O(1) completion tracking.

## How It Works

1. Deploy `Escrow` with fixed `client`, `contractor`, `arbiter`, payment token, and milestones.
2. Client funds the full escrow amount exactly once via `fund()`.
3. Milestones are settled by:
   - `releaseMilestone()` by client, or
   - `releaseAfterDeadline()` by contractor after due date.
4. If disputed, either party calls `raiseDispute()` and arbiter settles via `resolveDispute()`.
5. Funds are withdrawn using `withdraw()` from per-account allocated balances.

## Security Model Summary

- Reentrancy protection on high-impact external-call paths (`nonReentrant`).
- Strict role gating (`onlyClient`, `onlyParty`, `onlyArbiter`).
- Explicit state checks with custom errors for deterministic failure behavior.
- Allocation-bound invariant enforcement to prevent over-crediting.
- Pull-payment pattern to isolate transfer failures and reduce push-payment risk.

## Repository Structure

- `contracts/core/`: core contract implementation (`Escrow.sol`).
- `test/`: Foundry unit, revert-path, invariant-style, and fuzz tests.
- `docs/threat-model/`: security and threat-model documentation.
- `diagrams/`: architecture and interaction diagrams.
- `foundry.toml`: Foundry compiler and project configuration.

## Build

```bash
forge install
forge build
```

## Test

```bash
forge test -vv
```

## Security Review

- `docs/threat-model/SECURITY_REVIEW_V1.md`

## Design Principles

- Explicit state machine design.
- Invariant-first accounting.
- Pull-based value transfer.
- Immutable runtime configuration.
- Defensive, typed error handling.

## Why This Project Matters

This repository demonstrates production-relevant smart contract engineering discipline: formalized state transitions, explicit invariants, adversarial-path testing, and concrete threat-model documentation. It is intentionally scoped to correctness and security properties that protocol and security engineers evaluate during technical review.
