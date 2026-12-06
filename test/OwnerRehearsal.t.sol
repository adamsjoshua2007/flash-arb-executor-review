// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {Executor} from "../src/Executor.sol";
import {RpcUrls} from "./RpcUrls.sol";
import {IERC20, IUniswapV2Pair} from "../src/Interfaces.sol";

/// Stage 1 fork rehearsal (docs/LIVE_PILOT.md, docs/KEY_SCENARIOS.md) with the pilot's real owner address: the
/// AirGap Vault account on the offline phone. Everything runs on a local copy of mainnet; nothing is signed or sent.
/// The owner's calls are made with vm.prank (impersonation), so no key is needed or used: this rehearses what the
/// contract allows each address to do. Whether the phone can SIGN those calls is the Base Sepolia test.
///
///   python fork/forge.py test --match-contract OwnerRehearsal -vv --env FORK=true --env OWNER_ADDRESS=0x...
///
/// OWNER_ADDRESS is public (an address, not a key). Without it a stand-in address is used.
contract OwnerRehearsal is Test {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address constant UNI_V2 = 0xBb2b8038a1640196FbE3e38816F3e67Cba72D940;
    address constant SUSHI = 0xCEfF51756c56CeFFCA006cD410B03FFC46dd3a58;
    address constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address constant BALANCER = 0xBA12222222228d8Ba445958a75a0704d566BF2C8;
    address constant AAVE = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;

    address constant HOT = address(0xB0B); // executor key
    address constant NEW_HOT = address(0xB0B2); // its replacement
    address constant HARDWARE = address(0x4A4D); // a later hardware wallet
    address constant ATTACKER = address(0xBAD);

    address phone;
    Executor ex;
    bool enabled;

    function setUp() public {
        enabled = vm.envOr("FORK", false);
        if (!enabled) return;
        phone = vm.envOr("OWNER_ADDRESS", address(0xA11CE));
        vm.createSelectFork(RpcUrls.get("ETH_RPC_URL", "eth-mainnet", "https://ethereum-rpc.publicnode.com"));
        // Deployed by an ordinary account (not the phone): the owner is a constructor argument.
        vm.prank(address(0xDE9));
        ex = new Executor(phone, HOT, MORPHO, BALANCER, AAVE);
        address[] memory pools = new address[](2);
        (pools[0], pools[1]) = (UNI_V2, SUSHI);
        address[] memory toks = new address[](1);
        toks[0] = WETH;
        vm.startPrank(phone);
        ex.setPools(pools, true);
        ex.setTokens(toks, true);
        vm.stopPrank();
        console2.log("owner (phone):", phone);
    }

    modifier forkOnly() {
        vm.skip(!enabled);
        _;
    }

    // ------------------------------------------------------------------------------------------ helpers

    function _hop(address pool, address tokenIn) internal pure returns (Executor.Hop memory) {
        bool in0 = (tokenIn == WBTC) == (WBTC < WETH);
        return Executor.Hop(pool, Executor.PoolKind.V2, in0, 30);
    }

    /// Open a gap (push Uniswap V2's WBTC price up) and return a profitable plan that closes it via SushiSwap.
    function _gapPlan() internal returns (Executor.Plan memory p) {
        (uint112 r0, uint112 r1,) = IUniswapV2Pair(UNI_V2).getReserves();
        bool wbtc0 = WBTC < WETH;
        uint256 wethIn = (wbtc0 ? uint256(r1) : uint256(r0)) / 10;
        (uint256 rIn, uint256 rOut) = wbtc0 ? (uint256(r1), uint256(r0)) : (uint256(r0), uint256(r1));
        uint256 out = wethIn * 997 * rOut / (rIn * 1000 + wethIn * 997);
        address whale = address(0x5EED);
        deal(WETH, whale, wethIn);
        vm.startPrank(whale);
        IERC20(WETH).transfer(UNI_V2, wethIn);
        IUniswapV2Pair(UNI_V2).swap(wbtc0 ? out : 0, wbtc0 ? 0 : out, whale, "");
        vm.stopPrank();
        Executor.Hop[] memory h = new Executor.Hop[](2);
        h[0] = _hop(SUSHI, WETH);
        h[1] = _hop(UNI_V2, WBTC);
        p = Executor.Plan(Executor.Provider.Morpho, WETH, 1 ether, 1, uint64(block.number), h);
    }

    function _trades(address caller, Executor.Plan memory p) internal returns (bool ok) {
        vm.prank(caller);
        try ex.execute(p) returns (uint256) {
            ok = true;
        } catch {}
    }

    // ------------------------------------------------------------------------------------------ rehearsals

    /// The normal case: the executor trades, the profit lands at the phone's address, the contract keeps nothing.
    function test_rehearse_profit_reaches_the_phone() public forkOnly {
        Executor.Plan memory p = _gapPlan();
        uint256 before = IERC20(WETH).balanceOf(phone);
        vm.prank(HOT);
        uint256 profit = ex.execute(p);
        assertGt(profit, 0);
        assertEq(IERC20(WETH).balanceOf(phone) - before, profit, "profit to the phone");
        assertEq(IERC20(WETH).balanceOf(address(ex)), 0, "contract keeps nothing");
        assertEq(IERC20(WETH).balanceOf(HOT), 0, "executor gets nothing");
    }

    /// Scenario 1: executor key stolen. The phone disables it, then installs a new one.
    function test_rehearse_executor_stolen() public forkOnly {
        Executor.Plan memory p = _gapPlan();
        vm.prank(phone);
        ex.setExecutor(address(0));
        assertFalse(_trades(HOT, p), "stolen key cannot trade");
        vm.prank(HOT);
        vm.expectRevert();
        ex.setPaused(true); // no longer the executor, so not even the kill switch
        vm.prank(phone);
        ex.setExecutor(NEW_HOT);
        assertFalse(_trades(HOT, p), "old key still refused");
        assertTrue(_trades(NEW_HOT, p), "new key trades");
    }

    /// The kill switch: the executor can pause but never unpause; only the phone resumes.
    function test_rehearse_kill_switch() public forkOnly {
        Executor.Plan memory p = _gapPlan();
        vm.prank(HOT);
        ex.setPaused(true);
        assertFalse(_trades(HOT, p), "paused: no trade");
        vm.prank(HOT);
        vm.expectRevert();
        ex.setPaused(false);
        vm.prank(ATTACKER);
        vm.expectRevert();
        ex.setPaused(false);
        vm.prank(phone);
        ex.setPaused(false);
        assertTrue(_trades(HOT, p), "resumed by the owner");
    }

    /// Moving ownership from the phone to a hardware wallet later: two steps, nobody else can accept, and the
    /// phone keeps control until the new owner accepts.
    function test_rehearse_move_owner_to_hardware_wallet() public forkOnly {
        vm.prank(phone);
        ex.transferOwnership(HARDWARE);
        assertEq(ex.owner(), phone, "still the phone until accepted");
        vm.prank(ATTACKER);
        vm.expectRevert();
        ex.acceptOwnership();
        vm.prank(HARDWARE);
        ex.acceptOwnership();
        assertEq(ex.owner(), HARDWARE);
        vm.prank(phone);
        vm.expectRevert();
        ex.setExecutor(ATTACKER);
        Executor.Plan memory p = _gapPlan();
        vm.prank(HOT);
        uint256 profit = ex.execute(p);
        assertEq(IERC20(WETH).balanceOf(HARDWARE), profit, "profit follows the new owner");
    }

    /// Tokens sent to the contract by mistake can only go back to the owner.
    function test_rehearse_rescue_goes_only_to_the_owner() public forkOnly {
        deal(WETH, address(ex), 0.3 ether);
        vm.prank(ATTACKER);
        vm.expectRevert();
        ex.rescue(WETH, 0.3 ether);
        vm.prank(HOT);
        vm.expectRevert();
        ex.rescue(WETH, 0.3 ether);
        uint256 before = IERC20(WETH).balanceOf(phone);
        vm.prank(phone);
        ex.rescue(WETH, 0.3 ether);
        assertEq(IERC20(WETH).balanceOf(phone) - before, 0.3 ether);
    }

    /// Nobody but the phone can change anything.
    function test_rehearse_strangers_change_nothing() public forkOnly {
        address[] memory one = new address[](1);
        one[0] = ATTACKER;
        address[2] memory who = [ATTACKER, HOT];
        for (uint256 i; i < 2; ++i) {
            vm.startPrank(who[i]);
            vm.expectRevert();
            ex.setExecutor(who[i]);
            vm.expectRevert();
            ex.setPools(one, true);
            vm.expectRevert();
            ex.setTokens(one, true);
            vm.expectRevert();
            ex.transferOwnership(who[i]);
            vm.stopPrank();
        }
        assertEq(ex.owner(), phone);
        assertEq(ex.executor(), HOT);
    }
}
