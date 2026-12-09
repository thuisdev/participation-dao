// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

import {Treasury} from "../src/Treasury.sol";

/// @title TreasuryTest
/// @notice Unit tests for the custom Treasury logic: owner-only payouts, input checks, the
///         pauser veto, governance recovery and reentrancy protection. Inherited OpenZeppelin behaviour (Ownable2Step
///         transfers, Pausable internals) is not re-tested.
contract TreasuryTest is Test {
    // -------------------------------------------------------------------------
    // Constants
    // -------------------------------------------------------------------------

    uint256 private constant TREASURY_ETH = 1 ether;
    uint256 private constant TREASURY_TOKENS = 1_000e18;
    uint256 private constant GRANT_AMOUNT = 0.1 ether;
    uint256 private constant TOKEN_AMOUNT = 100e18;

    // -------------------------------------------------------------------------
    // State
    // -------------------------------------------------------------------------

    Treasury private _treasury;
    MockERC20 private _erc20;
    address private _owner;
    address private _pauser;
    address private _receiver;
    address private _stranger;

    // -------------------------------------------------------------------------
    // Setup
    // -------------------------------------------------------------------------

    function setUp() public {
        _owner = makeAddr("timelock");
        _pauser = makeAddr("pauser");
        _receiver = makeAddr("receiver");
        _stranger = makeAddr("stranger");

        _treasury = new Treasury(_owner, _pauser);
        vm.deal(address(_treasury), TREASURY_ETH);

        _erc20 = new MockERC20();
        _erc20.mint(address(_treasury), TREASURY_TOKENS);
    }

    // -------------------------------------------------------------------------
    // Constructor
    // -------------------------------------------------------------------------

    /// @notice The timelock owns the Treasury and the initial pauser is set.
    function test_constructor_validParams_setsOwnerAndPauser() public view {
        assertEq(_treasury.owner(), _owner);
        assertEq(_treasury.pauser(), _pauser);
    }

    /// @notice A Treasury without owner could never release funds, so the zero address is rejected.
    function test_constructor_zeroOwner_revertsInvalidOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new Treasury(address(0), _pauser);
    }

    // -------------------------------------------------------------------------
    // releaseETH
    // -------------------------------------------------------------------------

    /// @notice The owner releases ETH, the receiver gets it and GrantReleased is emitted.
    function test_releaseETH_byOwner_sendsEthAndEmits() public {
        vm.expectEmit(true, false, false, true, address(_treasury));
        emit Treasury.GrantReleased(_receiver, GRANT_AMOUNT);

        vm.prank(_owner);
        _treasury.releaseETH(payable(_receiver), GRANT_AMOUNT);

        assertEq(_receiver.balance, GRANT_AMOUNT);
        assertEq(address(_treasury).balance, TREASURY_ETH - GRANT_AMOUNT);
    }

    /// @notice Only the owner (timelock) can release ETH, so funds only move through a proposal.
    function test_releaseETH_byNonOwner_revertsUnauthorized() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, _stranger));
        vm.prank(_stranger);
        _treasury.releaseETH(payable(_stranger), GRANT_AMOUNT);
    }

    /// @notice The zero address is rejected as receiver.
    function test_releaseETH_zeroReceiver_revertsZeroAddress() public {
        vm.expectRevert(Treasury.ZeroAddress.selector);
        vm.prank(_owner);
        _treasury.releaseETH(payable(address(0)), GRANT_AMOUNT);
    }

    /// @notice A payout of zero is rejected.
    function test_releaseETH_zeroAmount_revertsZeroAmount() public {
        vm.expectRevert(Treasury.ZeroAmount.selector);
        vm.prank(_owner);
        _treasury.releaseETH(payable(_receiver), 0);
    }

    /// @notice Requesting more ETH than the Treasury holds reverts with both amounts.
    function test_releaseETH_aboveBalance_revertsInsufficientBalance() public {
        uint256 requested = TREASURY_ETH + 1;
        vm.expectRevert(abi.encodeWithSelector(Treasury.InsufficientBalance.selector, TREASURY_ETH, requested));
        vm.prank(_owner);
        _treasury.releaseETH(payable(_receiver), requested);
    }

    /// @notice A receiver that rejects ETH makes the payout revert instead of silently losing it.
    function test_releaseETH_rejectingReceiver_revertsTransferFailed() public {
        RejectingReceiver rejecter = new RejectingReceiver();
        vm.expectRevert(Treasury.TransferFailed.selector);
        vm.prank(_owner);
        _treasury.releaseETH(payable(address(rejecter)), GRANT_AMOUNT);
    }

    /// @notice A receiver cannot re-enter releaseETH during the transfer, even if it is the owner.
    function test_releaseETH_reentrantReceiver_reverts() public {
        ReentrantOwner attacker = new ReentrantOwner();
        Treasury treasury = new Treasury(address(attacker), _pauser);
        vm.deal(address(treasury), TREASURY_ETH);
        attacker.setTreasury(treasury);

        // The inner call reverts with ReentrancyGuardReentrantCall, so the outer transfer fails
        vm.expectRevert(Treasury.TransferFailed.selector);
        attacker.attack(GRANT_AMOUNT);

        assertEq(address(treasury).balance, TREASURY_ETH);
    }

    // -------------------------------------------------------------------------
    // releaseERC20
    // -------------------------------------------------------------------------

    /// @notice The owner releases ERC20 tokens and ERC20Released is emitted.
    function test_releaseERC20_byOwner_sendsTokensAndEmits() public {
        vm.expectEmit(true, true, false, true, address(_treasury));
        emit Treasury.ERC20Released(IERC20(address(_erc20)), _receiver, TOKEN_AMOUNT);

        vm.prank(_owner);
        _treasury.releaseERC20(_erc20, _receiver, TOKEN_AMOUNT);

        assertEq(_erc20.balanceOf(_receiver), TOKEN_AMOUNT);
        assertEq(_erc20.balanceOf(address(_treasury)), TREASURY_TOKENS - TOKEN_AMOUNT);
    }

    /// @notice Only the owner can release ERC20 tokens.
    function test_releaseERC20_byNonOwner_revertsUnauthorized() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, _stranger));
        vm.prank(_stranger);
        _treasury.releaseERC20(_erc20, _stranger, TOKEN_AMOUNT);
    }

    /// @notice Requesting more tokens than the Treasury holds reverts with both amounts.
    function test_releaseERC20_aboveBalance_revertsInsufficientBalance() public {
        uint256 requested = TREASURY_TOKENS + 1;
        vm.expectRevert(abi.encodeWithSelector(Treasury.InsufficientBalance.selector, TREASURY_TOKENS, requested));
        vm.prank(_owner);
        _treasury.releaseERC20(_erc20, _receiver, requested);
    }

    // -------------------------------------------------------------------------
    // Pausing
    // -------------------------------------------------------------------------

    /// @notice The pauser can stop payouts without a proposal, and both payout paths are blocked.
    function test_pause_byPauser_blocksPayouts() public {
        vm.prank(_pauser);
        _treasury.pause();

        vm.startPrank(_owner);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        _treasury.releaseETH(payable(_receiver), GRANT_AMOUNT);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        _treasury.releaseERC20(_erc20, _receiver, TOKEN_AMOUNT);
        vm.stopPrank();
    }

    /// @notice The owner can also pause, e.g. through an emergency proposal.
    function test_pause_byOwner_pauses() public {
        vm.prank(_owner);
        _treasury.pause();
        assertTrue(_treasury.paused());
    }

    /// @notice Accounts that are neither pauser nor owner cannot pause.
    function test_pause_byStranger_revertsNotPauser() public {
        vm.expectRevert(abi.encodeWithSelector(Treasury.NotPauser.selector, _stranger));
        vm.prank(_stranger);
        _treasury.pause();
    }

    /// @notice The pauser can resume payouts.
    function test_unpause_byPauser_allowsPayouts() public {
        vm.prank(_pauser);
        _treasury.pause();
        vm.prank(_pauser);
        _treasury.unpause();

        vm.prank(_owner);
        _treasury.releaseETH(payable(_receiver), GRANT_AMOUNT);
        assertEq(_receiver.balance, GRANT_AMOUNT);
    }

    // -------------------------------------------------------------------------
    // setPauser
    // -------------------------------------------------------------------------

    /// @notice The owner replaces the pauser, PauserUpdated is emitted and the old pauser loses access.
    function test_setPauser_byOwner_replacesPauser() public {
        address newPauser = makeAddr("newPauser");

        vm.expectEmit(true, true, false, false, address(_treasury));
        emit Treasury.PauserUpdated(_pauser, newPauser);
        vm.prank(_owner);
        _treasury.setPauser(newPauser);

        assertEq(_treasury.pauser(), newPauser);
        vm.expectRevert(abi.encodeWithSelector(Treasury.NotPauser.selector, _pauser));
        vm.prank(_pauser);
        _treasury.pause();
    }

    /// @notice The pauser cannot appoint itself or anyone else, only governance can.
    function test_setPauser_byPauser_revertsUnauthorized() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, _pauser));
        vm.prank(_pauser);
        _treasury.setPauser(_stranger);
    }

    /// @notice A pauser that keeps blocking payouts is removed, unpaused and the payout executed in one batch,
    ///         like a single proposal executed by the timelock.
    function test_governanceBatch_removePauserUnpauseAndPay_recoversFromBlockingPauser() public {
        vm.prank(_pauser);
        _treasury.pause();

        vm.startPrank(_owner);
        _treasury.setPauser(address(0));
        _treasury.unpause();
        _treasury.releaseETH(payable(_receiver), GRANT_AMOUNT);
        vm.stopPrank();

        assertEq(_receiver.balance, GRANT_AMOUNT);
        vm.expectRevert(abi.encodeWithSelector(Treasury.NotPauser.selector, _pauser));
        vm.prank(_pauser);
        _treasury.pause();
    }
}

// -----------------------------------------------------------------------------
// Test helpers
// -----------------------------------------------------------------------------

/// @notice Minimal ERC20 the Treasury can hold.
contract MockERC20 is ERC20 {
    constructor() ERC20("Mock", "MOCK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Receiver without receive or fallback, so every ETH transfer to it fails.
contract RejectingReceiver {}

/// @notice Owner of a Treasury that tries to call releaseETH again while receiving ETH.
contract ReentrantOwner {
    Treasury private _treasury;
    uint256 private _amount;

    function setTreasury(Treasury treasury) external {
        _treasury = treasury;
    }

    function attack(uint256 amount) external {
        _amount = amount;
        _treasury.releaseETH(payable(address(this)), amount);
    }

    receive() external payable {
        _treasury.releaseETH(payable(address(this)), _amount);
    }
}