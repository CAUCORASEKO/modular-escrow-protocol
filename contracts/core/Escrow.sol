// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";

/// @title MilestoneEscrow
/// @notice Production-oriented escrow contract for ETH and ERC20 milestone payments.
/// @dev token == address(0) denotes native ETH escrow.
contract Escrow is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant MAX_MILESTONES = 50;

    enum EscrowState {
        Unfunded,
        Active,
        Disputed,
        Completed,
        Cancelled
    }

    enum MilestoneStatus {
        None,
        Pending,
        Released,
        Disputed,
        Resolved
    }

    /// @dev Packed into a single storage slot.
    struct Milestone {
        uint128 amount;
        uint64 dueDate;
        uint8 status;
    }

    struct MilestoneInput {
        uint128 amount;
        uint64 dueDate;
    }

    error ZeroAddress();
    error InvalidMilestoneConfig();
    error InvalidState(EscrowState expected, EscrowState current);
    error Unauthorized();
    error FundingAmountMismatch();
    error InvalidPaymentToken();
    error EscrowAlreadyFunded();
    error InvalidMilestoneIndex();
    error InvalidMilestoneStatus(uint8 expected, uint8 current);
    error ArbiterNotConfigured();
    error InvalidResolutionSplit();
    error NothingToWithdraw();
    error TransferFailed();
    error InvariantViolation();
    error DeadlineNotReached();

    event EscrowFunded(address indexed client, address indexed token, uint256 amount);
    event MilestoneReleased(uint256 indexed milestoneId, uint256 amount);
    event DisputeRaised(uint256 indexed milestoneId, address indexed raisedBy);
    event DisputeResolved(
        uint256 indexed milestoneId,
        uint256 clientShare,
        uint256 contractorShare,
        address indexed arbiter
    );
    event Withdrawal(address indexed account, uint256 amount);
    event EscrowStateChanged(EscrowState previousState, EscrowState newState);
    event EscrowCancelled(address indexed client);

    address public immutable client;
    address public immutable contractor;
    address public immutable arbiter; // Optional, can be address(0)
    address public immutable token; // address(0) => ETH

    EscrowState public state;
    uint256 public immutable totalAmount;
    uint256 public fundedAmount;
    uint256 public totalAllocated;
    uint256 public finalizedCount;

    mapping(address => uint256) public withdrawable;
    Milestone[] private _milestones;

    modifier onlyClient() {
        if (msg.sender != client) revert Unauthorized();
        _;
    }

    modifier onlyArbiter() {
        if (msg.sender != arbiter) revert Unauthorized();
        _;
    }

    modifier onlyParty() {
        if (msg.sender != client && msg.sender != contractor) revert Unauthorized();
        _;
    }

    constructor(
        address client_,
        address contractor_,
        address arbiter_,
        address token_,
        MilestoneInput[] memory milestones_
    ) {
        if (client_ == address(0) || contractor_ == address(0)) revert ZeroAddress();
        if (client_ == contractor_) revert InvalidMilestoneConfig();
        if (milestones_.length == 0) revert InvalidMilestoneConfig();
        if (milestones_.length > MAX_MILESTONES) revert InvalidMilestoneConfig();
        if (token_ != address(0) && token_.code.length == 0) revert InvalidPaymentToken();

        client = client_;
        contractor = contractor_;
        arbiter = arbiter_;
        token = token_;
        state = EscrowState.Unfunded;

        uint256 amountSum;
        uint256 length = milestones_.length;
        for (uint256 i = 0; i < length; ++i) {
            MilestoneInput memory m = milestones_[i];
            if (m.amount == 0) revert InvalidMilestoneConfig();

            _milestones.push(
                Milestone({
                    amount: m.amount,
                    dueDate: m.dueDate,
                    status: uint8(MilestoneStatus.Pending)
                })
            );
            amountSum += uint256(m.amount);
        }

        totalAmount = amountSum;
    }

    receive() external payable {
        if (token != address(0)) revert InvalidPaymentToken();
        if (state != EscrowState.Unfunded) revert InvalidState(EscrowState.Unfunded, state);
        if (msg.sender != client) revert Unauthorized();
    }

    /// @notice Fully funds the escrow in one transaction.
    /// @dev Client funds exactly `totalAmount`.
    function fund() external payable onlyClient nonReentrant {
        if (state != EscrowState.Unfunded) revert InvalidState(EscrowState.Unfunded, state);
        if (fundedAmount != 0) revert EscrowAlreadyFunded();

        uint256 amount = totalAmount;
        _collectFunds(amount);

        fundedAmount = amount;
        _setState(EscrowState.Active);
        emit EscrowFunded(msg.sender, token, amount);
    }

    /// @notice Client releases a pending milestone to contractor (pull-payment credit).
    function releaseMilestone(uint256 milestoneId) external onlyClient nonReentrant {
        if (state != EscrowState.Active) revert InvalidState(EscrowState.Active, state);
        Milestone storage milestone = _getMilestoneStorage(milestoneId);
        _requireMilestoneStatus(milestone, MilestoneStatus.Pending);

        milestone.status = uint8(MilestoneStatus.Released);
        finalizedCount += 1;
        uint256 amount = uint256(milestone.amount);
        _allocate(contractor, amount);

        emit MilestoneReleased(milestoneId, amount);
        _finalizeIfCompleted();
    }

    /// @notice Either party can raise a dispute for a pending milestone if arbiter exists.
    function raiseDispute(uint256 milestoneId) external onlyParty {
        if (arbiter == address(0)) revert ArbiterNotConfigured();
        if (state != EscrowState.Active) revert InvalidState(EscrowState.Active, state);
        Milestone storage milestone = _getMilestoneStorage(milestoneId);
        _requireMilestoneStatus(milestone, MilestoneStatus.Pending);

        milestone.status = uint8(MilestoneStatus.Disputed);
        _setState(EscrowState.Disputed);
        emit DisputeRaised(milestoneId, msg.sender);
    }

    /// @notice Arbiter resolves dispute and splits disputed milestone between parties.
    function resolveDispute(
        uint256 milestoneId,
        uint128 clientShare,
        uint128 contractorShare
    ) external onlyArbiter nonReentrant {
        if (state != EscrowState.Disputed) revert InvalidState(EscrowState.Disputed, state);
        Milestone storage milestone = _getMilestoneStorage(milestoneId);
        _requireMilestoneStatus(milestone, MilestoneStatus.Disputed);

        uint256 totalShare = uint256(clientShare) + uint256(contractorShare);
        if (totalShare != milestone.amount) revert InvalidResolutionSplit();

        milestone.status = uint8(MilestoneStatus.Resolved);
        finalizedCount += 1;
        if (clientShare > 0) _allocate(client, uint256(clientShare));
        if (contractorShare > 0) _allocate(contractor, uint256(contractorShare));

        emit DisputeResolved(milestoneId, clientShare, contractorShare, msg.sender);
        if (finalizedCount == _milestones.length) {
            _setState(EscrowState.Completed);
        } else {
            _setState(EscrowState.Active);
        }
    }

    /// @notice Contractor may release a pending milestone after its due date has passed.
    function releaseAfterDeadline(uint256 milestoneId) external nonReentrant {
        if (msg.sender != contractor) revert Unauthorized();
        if (state != EscrowState.Active) revert InvalidState(EscrowState.Active, state);
        Milestone storage milestone = _getMilestoneStorage(milestoneId);
        _requireMilestoneStatus(milestone, MilestoneStatus.Pending);
        if (block.timestamp <= milestone.dueDate) revert DeadlineNotReached();

        milestone.status = uint8(MilestoneStatus.Released);
        finalizedCount += 1;
        uint256 amount = uint256(milestone.amount);
        _allocate(contractor, amount);

        emit MilestoneReleased(milestoneId, amount);
        _finalizeIfCompleted();
    }

    /// @notice Cancels escrow before funding.
    function cancelUnfunded() external onlyClient {
        if (state != EscrowState.Unfunded) revert InvalidState(EscrowState.Unfunded, state);
        _setState(EscrowState.Cancelled);
        emit EscrowCancelled(msg.sender);
    }

    /// @notice Withdraws caller's available balance (pull-payment).
    function withdraw() external nonReentrant {
        uint256 amount = withdrawable[msg.sender];
        if (amount == 0) revert NothingToWithdraw();

        withdrawable[msg.sender] = 0;
        _payout(msg.sender, amount);
        emit Withdrawal(msg.sender, amount);
    }

    function milestoneCount() external view returns (uint256) {
        return _milestones.length;
    }

    function getMilestone(uint256 milestoneId) external view returns (Milestone memory) {
        if (milestoneId >= _milestones.length) revert InvalidMilestoneIndex();
        return _milestones[milestoneId];
    }

    function _collectFunds(uint256 amount) internal {
        if (token == address(0)) {
            if (msg.value != amount) revert FundingAmountMismatch();
            return;
        }
        if (msg.value != 0) revert FundingAmountMismatch();
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
    }

    function _payout(address to, uint256 amount) internal {
        if (token == address(0)) {
            (bool ok, ) = payable(to).call{value: amount}("");
            if (!ok) revert TransferFailed();
            return;
        }
        IERC20(token).safeTransfer(to, amount);
    }

    function _getMilestoneStorage(uint256 milestoneId) internal view returns (Milestone storage) {
        if (milestoneId >= _milestones.length) revert InvalidMilestoneIndex();
        return _milestones[milestoneId];
    }

    function _requireMilestoneStatus(
        Milestone storage milestone,
        MilestoneStatus expected
    ) internal view {
        uint8 current = milestone.status;
        if (current != uint8(expected)) revert InvalidMilestoneStatus(uint8(expected), current);
    }

    function _finalizeIfCompleted() internal {
        if (finalizedCount == _milestones.length) {
            _setState(EscrowState.Completed);
        }
    }

    function _allocate(address to, uint256 amount) internal {
        uint256 newTotalAllocated = totalAllocated + amount;
        if (newTotalAllocated > fundedAmount) revert InvariantViolation();
        totalAllocated = newTotalAllocated;
        withdrawable[to] += amount;
    }

    function _setState(EscrowState newState) internal {
        EscrowState oldState = state;
        state = newState;
        emit EscrowStateChanged(oldState, newState);
    }
}
