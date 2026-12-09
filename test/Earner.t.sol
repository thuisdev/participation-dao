// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

import {Earner} from "../src/Earner.sol";
import {ParticipationToken} from "../src/ParticipationToken.sol";
import {Treasury} from "../src/Treasury.sol";

/// @title EarnerTest
/// @notice Unit tests for the Earner: both earning actions, per-user and global caps, epoch
///         resets, the views and pausing. Inherited OpenZeppelin behaviour (AccessControl, Pausable, BitMaps) is not
///         re-tested.
contract EarnerTest is Test {
    // -------------------------------------------------------------------------
    // Constants
    // -------------------------------------------------------------------------

    uint48 private constant ADMIN_DELAY = 1 days;
    uint256 private constant STARTING_ETH = 10 ether;
    uint256 private constant FUNDING = 0.2 ether; // 20 points
    uint256 private constant FUNDING_POINTS = 20e18;
    uint256 private constant MAX_FUNDING = 0.5 ether; // 50 points, exactly the user cap

    // -------------------------------------------------------------------------
    // State
    // -------------------------------------------------------------------------

    ParticipationToken private _token;
    Treasury private _treasury;
    Earner private _earner;
    address private _admin;
    address private _pauser;
    address private _alice;
    address private _stranger;

    // Cached constants: vm.prank only applies to the next call, a constant getter would consume it
    uint256 private _checkInPoints;
    uint256 private _userCap;
    uint256 private _globalCap;
    uint256 private _epochDuration;

    // -------------------------------------------------------------------------
    // Setup
    // -------------------------------------------------------------------------

    function setUp() public {
        _admin = makeAddr("timelock");
        _pauser = makeAddr("pauser");
        _alice = makeAddr("alice");
        _stranger = makeAddr("stranger");

        _token = new ParticipationToken(_admin, ADMIN_DELAY);
        _treasury = new Treasury(_admin, _pauser);
        _earner = new Earner(_token, _treasury, _pauser, _admin);

        bytes32 minterRole = _token.MINTER_ROLE();
        vm.prank(_admin);
        _token.grantRole(minterRole, address(_earner));

        vm.deal(_alice, STARTING_ETH);

        _checkInPoints = _earner.CHECK_IN_POINTS();
        _userCap = _earner.USER_CAP_PER_EPOCH();
        _globalCap = _earner.GLOBAL_CAP_PER_EPOCH();
        _epochDuration = _earner.EPOCH_DURATION();
    }

    // -------------------------------------------------------------------------
    // Constructor
    // -------------------------------------------------------------------------

    /// @notice Without an admin nobody could manage roles, so the zero address is rejected.
    function test_constructor_zeroAdmin_revertsZeroAddress() public {
        vm.expectRevert(Earner.ZeroAddress.selector);
        new Earner(_token, _treasury, _pauser, address(0));
    }

    // -------------------------------------------------------------------------
    // checkIn
    // -------------------------------------------------------------------------

    /// @notice A check-in mints CHECK_IN_POINTS, marks the epoch and emits PointsEarned.
    function test_checkIn_firstInEpoch_mintsPointsAndEmits() public {
        vm.expectEmit(true, true, false, true, address(_earner));
        emit Earner.PointsEarned(_alice, 0, Earner.Action.CheckIn, _checkInPoints);

        vm.prank(_alice);
        _earner.checkIn();

        assertEq(_token.balanceOf(_alice), _checkInPoints);
        assertTrue(_earner.claimedCheckIn(_alice, 0));
    }

    /// @notice A second check-in in the same epoch reverts.
    function test_checkIn_twiceInEpoch_revertsAlreadyCheckedIn() public {
        vm.prank(_alice);
        _earner.checkIn();

        vm.expectRevert(abi.encodeWithSelector(Earner.AlreadyCheckedIn.selector, 0));
        vm.prank(_alice);
        _earner.checkIn();
    }

    /// @notice The check-in is available again in the next epoch.
    function test_checkIn_nextEpoch_succeeds() public {
        vm.prank(_alice);
        _earner.checkIn();

        vm.warp(vm.getBlockTimestamp() + _epochDuration);
        vm.prank(_alice);
        _earner.checkIn();

        assertEq(_token.balanceOf(_alice), 2 * _checkInPoints);
        assertTrue(_earner.claimedCheckIn(_alice, 1));
    }

    // -------------------------------------------------------------------------
    // fundTreasury
    // -------------------------------------------------------------------------

    /// @notice Funding without ETH reverts.
    function test_fundTreasury_zeroValue_revertsZeroAmount() public {
        vm.expectRevert(Earner.ZeroAmount.selector);
        vm.prank(_alice);
        _earner.fundTreasury();
    }

    /// @notice Funding forwards the ETH to the Treasury and mints POINTS_PER_ETH points per ETH.
    function test_fundTreasury_validValue_forwardsEthAndMintsPoints() public {
        vm.expectEmit(true, true, false, true, address(_earner));
        emit Earner.PointsEarned(_alice, 0, Earner.Action.Funding, FUNDING_POINTS);

        vm.prank(_alice);
        _earner.fundTreasury{value: FUNDING}();

        assertEq(address(_treasury).balance, FUNDING);
        assertEq(address(_earner).balance, 0);
        assertEq(_token.balanceOf(_alice), FUNDING_POINTS);
    }

    /// @notice Funding above the user cap reverts and the ETH stays with the user.
    function test_fundTreasury_aboveUserCap_revertsUserCapExceeded() public {
        uint256 funding = MAX_FUNDING + 0.01 ether;
        vm.expectRevert(abi.encodeWithSelector(Earner.UserCapExceeded.selector, _userCap, funding * 100));
        vm.prank(_alice);
        _earner.fundTreasury{value: funding}();

        assertEq(_alice.balance, STARTING_ETH);
    }

    /// @notice The user cap counts both actions together, so a check-in after maxed funding reverts.
    function test_checkIn_afterUserCapReached_revertsUserCapExceeded() public {
        vm.prank(_alice);
        _earner.fundTreasury{value: MAX_FUNDING}();

        vm.expectRevert(abi.encodeWithSelector(Earner.UserCapExceeded.selector, 0, _checkInPoints));
        vm.prank(_alice);
        _earner.checkIn();
    }

    /// @notice Once all users together reach the global cap, further awards revert.
    function test_fundTreasury_globalCapReached_revertsGlobalCapExceeded() public {
        uint256 maxedUsers = _globalCap / _userCap; // 20 users with 50 points each
        for (uint256 i = 0; i < maxedUsers; ++i) {
            address user = makeAddr(string(abi.encodePacked("user", vm.toString(i))));
            vm.deal(user, MAX_FUNDING);
            vm.prank(user);
            _earner.fundTreasury{value: MAX_FUNDING}();
        }
        assertEq(_earner.remainingGlobalCap(), 0);

        vm.expectRevert(abi.encodeWithSelector(Earner.GlobalCapExceeded.selector, 0, _checkInPoints));
        vm.prank(_alice);
        _earner.checkIn();
    }

    /// @notice Both caps reset in the next epoch.
    function test_remainingCaps_nextEpoch_reset() public {
        vm.prank(_alice);
        _earner.fundTreasury{value: MAX_FUNDING}();
        assertEq(_earner.remainingUserCap(_alice), 0);

        vm.warp(vm.getBlockTimestamp() + _epochDuration);

        assertEq(_earner.remainingUserCap(_alice), _userCap);
        assertEq(_earner.remainingGlobalCap(), _globalCap);
    }

    // -------------------------------------------------------------------------
    // Pausing
    // -------------------------------------------------------------------------

    /// @notice While paused, both earning actions are blocked.
    function test_pause_byPauser_blocksBothActions() public {
        vm.prank(_pauser);
        _earner.pause();

        vm.startPrank(_alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        _earner.checkIn();
        vm.expectRevert(Pausable.EnforcedPause.selector);
        _earner.fundTreasury{value: FUNDING}();
        vm.stopPrank();
    }

    /// @notice Accounts without PAUSER_ROLE cannot pause.
    function test_pause_byStranger_revertsUnauthorizedAccount() public {
        bytes32 pauserRole = _earner.PAUSER_ROLE();
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, _stranger, pauserRole)
        );
        vm.prank(_stranger);
        _earner.pause();
    }

    /// @notice After unpausing, earning works again.
    function test_unpause_byPauser_allowsCheckIn() public {
        vm.startPrank(_pauser);
        _earner.pause();
        _earner.unpause();
        vm.stopPrank();

        vm.prank(_alice);
        _earner.checkIn();
        assertEq(_token.balanceOf(_alice), _checkInPoints);
    }

    // -------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------

    /// @notice CurrentEpoch starts at 0 and increases by one every EPOCH_DURATION.
    function test_currentEpoch_afterWarp_increases() public {
        assertEq(_earner.currentEpoch(), 0);

        vm.warp(vm.getBlockTimestamp() + _epochDuration - 1);
        assertEq(_earner.currentEpoch(), 0);

        vm.warp(vm.getBlockTimestamp() + 1);
        assertEq(_earner.currentEpoch(), 1);
    }

    /// @notice The remaining caps shrink by exactly the awarded points.
    function test_remainingCaps_afterCheckIn_decreaseByPoints() public {
        vm.prank(_alice);
        _earner.checkIn();

        assertEq(_earner.remainingUserCap(_alice), _userCap - _checkInPoints);
        assertEq(_earner.remainingGlobalCap(), _globalCap - _checkInPoints);
        assertFalse(_earner.claimedCheckIn(_alice, 1));
    }
}