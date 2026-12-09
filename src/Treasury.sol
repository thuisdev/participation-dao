// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

/// @title Treasury - ETH and ERC20 vault of the Participation DAO
/// @author Adrian (thuisdev)
/// @notice Holds the ETH and ERC20 tokens the DAO receives, mainly ETH via Earner.fundTreasury. Funds can only leave
///         through an approved governance proposal executed by the timelock, and payouts can be paused in an emergency.
/// @dev Owned by the TimelockController from deployment. The owner is set directly in the constructor, so no
///      acceptOwnership proposal is needed; Ownable2Step still protects every later ownership transfer. Only the owner
///      can release ETH or ERC20 tokens, and both payout paths are protected by ReentrancyGuardTransient.
///      releaseETH is the concrete action that approved proposals execute. Single admin system: the owner (the
///      timelock) controls payouts and appoints the pauser; the pauser can stop payouts quickly as a veto, and the
///      owner can always replace the pauser and unpause in the same proposal.
contract Treasury is Ownable2Step, ReentrancyGuardTransient, Pausable {
    using SafeERC20 for IERC20;

    // -------------------------------------------------------------------------
    // State variables
    // -------------------------------------------------------------------------

    /// @notice Account allowed to pause and unpause releaseETH and releaseERC20 besides the owner.
    /// @dev Appointed by the owner via setPauser. Can be the zero address to disable the fast pause path.
    address public pauser;

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    /// @notice Emitted when ETH is released to a receiver.
    /// @dev Emitted before the transfer (checks-effects-interactions).
    /// @param receiver Account that receives the ETH.
    /// @param amount Amount released in wei.
    event GrantReleased(address indexed receiver, uint256 amount);

    /// @notice Emitted when ERC20 tokens are released to a receiver.
    /// @dev Emitted before the transfer (checks-effects-interactions).
    /// @param token ERC20 token that was released.
    /// @param receiver Account that receives the tokens.
    /// @param amount Amount released in the token's smallest unit.
    event ERC20Released(IERC20 indexed token, address indexed receiver, uint256 amount);

    /// @notice Emitted when the pauser changes.
    /// @param previousPauser Account that could pause before.
    /// @param newPauser Account that can pause now.
    event PauserUpdated(address indexed previousPauser, address indexed newPauser);

    // -------------------------------------------------------------------------
    // Errors
    // -------------------------------------------------------------------------

    /// @notice Thrown when the receiver is the zero address.
    error ZeroAddress();

    /// @notice Thrown when a payout of zero is requested.
    error ZeroAmount();

    /// @notice Thrown when the Treasury holds less ETH or tokens than requested.
    /// @param available Current balance of the Treasury (wei for ETH, smallest unit for tokens).
    /// @param requested Amount requested.
    error InsufficientBalance(uint256 available, uint256 requested);

    /// @notice Thrown when sending ETH to the receiver fails.
    error TransferFailed();

    /// @notice Thrown when pause or unpause is called by an account that is neither the pauser nor the owner.
    /// @param caller Account that called.
    error NotPauser(address caller);

    // -------------------------------------------------------------------------
    // Constructor
    // -------------------------------------------------------------------------

    /// @notice Deploys the Treasury with the timelock as owner and assigns the initial pauser.
    /// @dev Ownable reverts with OwnableInvalidOwner if `timelock_` is the zero address. Only the owner can
    ///      change the pauser afterwards.
    /// @param timelock_ TimelockController that owns the Treasury, executes approved payouts and appoints the pauser.
    /// @param initialPauser Account that can pause payouts without a proposal.
    // forge-lint: disable-next-line(missing-zero-check) zero pauser is allowed, it disables the fast pause path
    constructor(address timelock_, address initialPauser) Ownable(timelock_) {
        pauser = initialPauser;
        emit PauserUpdated(address(0), initialPauser);
    }

    // -------------------------------------------------------------------------
    // Receive
    // -------------------------------------------------------------------------

    /// @notice Accepts plain ETH transfers, e.g. funding forwarded by the Earner or direct donations.
    /// @dev Direct transfers do not earn points; only Earner.fundTreasury does. Not pausable, so funding never
    ///      gets stuck in the Earner while payouts are paused.
    receive() external payable {}

    // -------------------------------------------------------------------------
    // External functions
    // -------------------------------------------------------------------------

    /// @notice Sends ETH from the Treasury to a receiver.
    /// @dev Only callable by the owner (the timelock), so ETH only moves through an executed proposal.
    ///      Checks non-zero receiver, non-zero amount and sufficient balance. Blocked while paused; checks, then
    ///      event, then the ETH transfer as the last step, additionally guarded by nonReentrant.
    /// @param receiver Account that receives the ETH.
    /// @param amount Amount to send in wei.
    // forge-lint: disable-next-line(missing-zero-check)
    function releaseETH(address payable receiver, uint256 amount) external nonReentrant onlyOwner whenNotPaused {
        _checkReceiverAndAmount(receiver, amount);

        uint256 available = address(this).balance;
        if (amount > available) {
            revert InsufficientBalance(available, amount);
        }

        emit GrantReleased(receiver, amount);

        (bool success,) = receiver.call{value: amount}("");
        if (!success) {
            revert TransferFailed();
        }
    }

    /// @notice Sends ERC20 tokens held by the Treasury to a receiver.
    /// @dev The Treasury can hold any ERC20 and only the owner (the timelock) can release it, so no token gets
    ///      stuck. SafeERC20 reverts on failure and supports tokens that do not return a bool. Blocked while
    ///      paused; checks, then event, then the transfer, guarded by nonReentrant.
    /// @param token ERC20 token to release.
    /// @param receiver Account that receives the tokens.
    /// @param amount Amount to send in the token's smallest unit.
    function releaseERC20(IERC20 token, address receiver, uint256 amount)
        external
        nonReentrant
        onlyOwner
        whenNotPaused
    {
        _checkReceiverAndAmount(receiver, amount);

        uint256 available = token.balanceOf(address(this));
        if (amount > available) {
            revert InsufficientBalance(available, amount);
        }

        emit ERC20Released(token, receiver, amount);

        token.safeTransfer(receiver, amount);
    }

    /// @notice Replaces the pauser.
    /// @dev Only callable by the owner (the timelock), so changing the pauser needs a proposal. Setting the zero
    ///      address removes the fast pause path; the owner can still pause.
    /// @param newPauser Account that can pause from now on.
    // forge-lint: disable-next-line(missing-zero-check) zero pauser is allowed, it disables the fast pause path
    function setPauser(address newPauser) external onlyOwner {
        emit PauserUpdated(pauser, newPauser);
        pauser = newPauser;
    }

    /// @notice Pauses releaseETH and releaseERC20.
    /// @dev Callable by the pauser or the owner. Emits Paused. A proposal queued during the pause can only be
    ///      executed after unpausing.
    function pause() external {
        _checkPauserOrOwner();
        _pause();
    }

    /// @notice Resumes releaseETH and releaseERC20.
    /// @dev Callable by the pauser or the owner. Emits Unpaused. Governance can recover from a pauser that blocks
    ///      payouts with one batch proposal: setPauser, unpause, then the payout.
    function unpause() external {
        _checkPauserOrOwner();
        _unpause();
    }

    // -------------------------------------------------------------------------
    // Private functions
    // -------------------------------------------------------------------------

    /// @notice Reverts unless the caller is the pauser or the owner.
    /// @dev Shared access check of pause and unpause.
    function _checkPauserOrOwner() private view {
        if (msg.sender != pauser && msg.sender != owner()) {
            revert NotPauser(msg.sender);
        }
    }

    /// @notice Reverts if the receiver is the zero address or the amount is zero.
    /// @dev Shared input checks of releaseETH and releaseERC20.
    /// @param receiver Account that would receive the payout.
    /// @param amount Requested payout amount.
    function _checkReceiverAndAmount(address receiver, uint256 amount) private pure {
        if (receiver == address(0)) {
            revert ZeroAddress();
        }
        if (amount == 0) {
            revert ZeroAmount();
        }
    }
}