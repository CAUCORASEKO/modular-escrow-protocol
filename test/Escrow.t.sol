// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {Escrow} from "../contracts/core/Escrow.sol";

contract MockERC20 is ERC20 {
    constructor() ERC20("Mock Token", "MOCK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract EscrowTest is Test {
    address internal client = makeAddr("client");
    address internal contractor = makeAddr("contractor");
    address internal arbiter = makeAddr("arbiter");

    uint128 internal constant AMOUNT_1 = 1 ether;
    uint128 internal constant AMOUNT_2 = 2 ether;
    uint64 internal dueDate1;
    uint64 internal dueDate2;

    Escrow internal escrowETH;
    Escrow internal escrowERC20;
    MockERC20 internal mockToken;

    function setUp() public {
        dueDate1 = uint64(block.timestamp + 7 days);
        dueDate2 = uint64(block.timestamp + 14 days);

        Escrow.MilestoneInput[] memory milestones = _buildMilestones(AMOUNT_1, AMOUNT_2, dueDate1, dueDate2);

        escrowETH = new Escrow(client, contractor, arbiter, address(0), milestones);

        mockToken = new MockERC20();
        escrowERC20 = new Escrow(client, contractor, arbiter, address(mockToken), milestones);
    }

    function testFundETH() public {
        uint256 totalAmount = escrowETH.totalAmount();

        vm.deal(client, totalAmount);
        vm.prank(client);
        escrowETH.fund{value: totalAmount}();

        assertEq(uint256(escrowETH.state()), uint256(Escrow.EscrowState.Active));
        assertEq(escrowETH.fundedAmount(), totalAmount);
        assertEq(address(escrowETH).balance, totalAmount);
    }

    function testFundERC20() public {
        uint256 totalAmount = escrowERC20.totalAmount();

        mockToken.mint(client, totalAmount);
        vm.startPrank(client);
        mockToken.approve(address(escrowERC20), totalAmount);
        escrowERC20.fund();
        vm.stopPrank();

        assertEq(uint256(escrowERC20.state()), uint256(Escrow.EscrowState.Active));
        assertEq(escrowERC20.fundedAmount(), totalAmount);
        assertEq(mockToken.balanceOf(address(escrowERC20)), totalAmount);
    }

    function testReleaseMilestone() public {
        _fundETHEscrow();

        vm.prank(client);
        escrowETH.releaseMilestone(0);

        Escrow.Milestone memory milestone = escrowETH.getMilestone(0);
        assertEq(milestone.amount, AMOUNT_1);
        assertEq(milestone.status, uint8(Escrow.MilestoneStatus.Released));
        assertEq(escrowETH.withdrawable(contractor), uint256(AMOUNT_1));
        assertEq(escrowETH.finalizedCount(), 1);
        assertEq(escrowETH.totalAllocated(), uint256(AMOUNT_1));
    }

    function testReleaseAfterDeadline() public {
        _fundETHEscrow();

        vm.warp(uint256(dueDate1) + 1);
        vm.prank(contractor);
        escrowETH.releaseAfterDeadline(0);

        Escrow.Milestone memory milestone = escrowETH.getMilestone(0);
        assertEq(milestone.dueDate, dueDate1);
        assertEq(milestone.status, uint8(Escrow.MilestoneStatus.Released));
        assertEq(escrowETH.withdrawable(contractor), uint256(AMOUNT_1));
    }

    function testRaiseAndResolveDispute() public {
        _fundETHEscrow();

        vm.prank(contractor);
        escrowETH.raiseDispute(0);
        assertEq(uint256(escrowETH.state()), uint256(Escrow.EscrowState.Disputed));

        uint128 clientShare = 0.4 ether;
        uint128 contractorShare = uint128(AMOUNT_1 - clientShare);

        vm.prank(arbiter);
        escrowETH.resolveDispute(0, clientShare, contractorShare);

        Escrow.Milestone memory milestone = escrowETH.getMilestone(0);
        assertEq(milestone.status, uint8(Escrow.MilestoneStatus.Resolved));
        assertEq(uint256(escrowETH.state()), uint256(Escrow.EscrowState.Active));
        assertEq(escrowETH.withdrawable(client), uint256(clientShare));
        assertEq(escrowETH.withdrawable(contractor), uint256(contractorShare));
        assertEq(escrowETH.totalAllocated(), uint256(AMOUNT_1));

        vm.prank(client);
        escrowETH.releaseMilestone(1);

        assertEq(uint256(escrowETH.state()), uint256(Escrow.EscrowState.Completed));
        assertEq(escrowETH.finalizedCount(), 2);
    }

    function testCancelUnfunded() public {
        vm.prank(client);
        escrowETH.cancelUnfunded();

        assertEq(uint256(escrowETH.state()), uint256(Escrow.EscrowState.Cancelled));
    }

    function testRevert_NonClientFunding() public {
        uint256 totalAmount = escrowETH.totalAmount();
        vm.deal(contractor, totalAmount);

        vm.expectRevert(Escrow.Unauthorized.selector);
        vm.prank(contractor);
        escrowETH.fund{value: totalAmount}();
    }

    function testRevert_DoubleFunding() public {
        uint256 totalAmount = escrowETH.totalAmount();
        vm.deal(client, totalAmount * 2);

        vm.prank(client);
        escrowETH.fund{value: totalAmount}();

        vm.expectRevert(
            abi.encodeWithSelector(
                Escrow.InvalidState.selector,
                Escrow.EscrowState.Unfunded,
                Escrow.EscrowState.Active
            )
        );
        vm.prank(client);
        escrowETH.fund{value: totalAmount}();
    }

    function testRevert_InvalidMilestoneIndex() public {
        _fundETHEscrow();

        vm.expectRevert(Escrow.InvalidMilestoneIndex.selector);
        vm.prank(client);
        escrowETH.releaseMilestone(2);
    }

    function testRevert_DeadlineNotReached() public {
        _fundETHEscrow();

        vm.warp(uint256(dueDate1));
        vm.expectRevert(Escrow.DeadlineNotReached.selector);
        vm.prank(contractor);
        escrowETH.releaseAfterDeadline(0);
    }

    function testInvariant_TotalAllocatedNeverExceedsFunded() public {
        _fundETHEscrow();

        vm.prank(client);
        escrowETH.releaseMilestone(0);

        vm.prank(client);
        escrowETH.releaseMilestone(1);

        assertLe(escrowETH.totalAllocated(), escrowETH.fundedAmount());
        assertEq(escrowETH.totalAllocated(), escrowETH.totalAmount());
        assertEq(escrowETH.finalizedCount(), 2);
        assertEq(uint256(escrowETH.state()), uint256(Escrow.EscrowState.Completed));
    }

    function testFuzz_MilestoneAmounts(uint128 amount1, uint128 amount2) public {
        vm.assume(amount1 > 0 && amount2 > 0);
        uint256 totalAmount = uint256(amount1) + uint256(amount2);
        vm.assume(totalAmount <= 10_000_000 ether);

        Escrow.MilestoneInput[] memory milestones = _buildMilestones(
            amount1,
            amount2,
            uint64(block.timestamp + 1 days),
            uint64(block.timestamp + 2 days)
        );
        Escrow fuzzEscrow = new Escrow(client, contractor, arbiter, address(0), milestones);

        vm.deal(client, totalAmount);
        vm.prank(client);
        fuzzEscrow.fund{value: totalAmount}();

        vm.prank(client);
        fuzzEscrow.releaseMilestone(0);
        vm.prank(client);
        fuzzEscrow.releaseMilestone(1);

        assertEq(fuzzEscrow.totalAmount(), totalAmount);
        assertEq(fuzzEscrow.fundedAmount(), totalAmount);
        assertEq(fuzzEscrow.totalAllocated(), totalAmount);
        assertEq(fuzzEscrow.withdrawable(contractor), totalAmount);
        assertLe(fuzzEscrow.totalAllocated(), fuzzEscrow.fundedAmount());
    }

    function testWithdrawETH() public {
        _fundETHEscrow();

        vm.prank(client);
        escrowETH.releaseMilestone(0);

        vm.deal(contractor, 0);
        uint256 beforeBalance = contractor.balance;
        uint256 escrowBalanceBefore = address(escrowETH).balance;

        vm.prank(contractor);
        escrowETH.withdraw();

        assertEq(contractor.balance, beforeBalance + uint256(AMOUNT_1));
        assertEq(address(escrowETH).balance, escrowBalanceBefore - uint256(AMOUNT_1));
        assertEq(escrowETH.withdrawable(contractor), 0);
    }

    function testWithdrawERC20() public {
        uint256 totalAmount = escrowERC20.totalAmount();
        mockToken.mint(client, totalAmount);

        vm.prank(client);
        mockToken.approve(address(escrowERC20), totalAmount);

        vm.prank(client);
        escrowERC20.fund();

        vm.prank(client);
        escrowERC20.releaseMilestone(0);

        uint256 beforeBalance = mockToken.balanceOf(contractor);
        uint256 escrowBalanceBefore = mockToken.balanceOf(address(escrowERC20));

        vm.prank(contractor);
        escrowERC20.withdraw();

        assertEq(mockToken.balanceOf(contractor), beforeBalance + uint256(AMOUNT_1));
        assertEq(mockToken.balanceOf(address(escrowERC20)), escrowBalanceBefore - uint256(AMOUNT_1));
        assertEq(escrowERC20.withdrawable(contractor), 0);
    }

    function testRevert_ReceiveRejectsNonClient() public {
        vm.deal(contractor, 1 ether);

        vm.expectRevert(Escrow.Unauthorized.selector);
        vm.prank(contractor);
        (bool success,) = address(escrowETH).call{value: 1 ether}("");
        success;
    }

    function testWithdraw_RevertsWhenNothingToWithdraw() public {
        _fundETHEscrow();

        vm.expectRevert(Escrow.NothingToWithdraw.selector);
        vm.prank(contractor);
        escrowETH.withdraw();
    }

    function testCannotReleaseMilestoneTwice() public {
        _fundETHEscrow();

        vm.prank(client);
        escrowETH.releaseMilestone(0);

        vm.expectRevert(
            abi.encodeWithSelector(
                Escrow.InvalidMilestoneStatus.selector,
                uint8(Escrow.MilestoneStatus.Pending),
                uint8(Escrow.MilestoneStatus.Released)
            )
        );
        vm.prank(client);
        escrowETH.releaseMilestone(0);
    }

    function _fundETHEscrow() internal {
        uint256 totalAmount = escrowETH.totalAmount();
        vm.deal(client, totalAmount);
        vm.prank(client);
        escrowETH.fund{value: totalAmount}();
    }

    function _buildMilestones(
        uint128 amount1,
        uint128 amount2,
        uint64 firstDueDate,
        uint64 secondDueDate
    ) internal pure returns (Escrow.MilestoneInput[] memory milestones) {
        milestones = new Escrow.MilestoneInput[](2);
        milestones[0] = Escrow.MilestoneInput({amount: amount1, dueDate: firstDueDate});
        milestones[1] = Escrow.MilestoneInput({amount: amount2, dueDate: secondDueDate});
    }
}
