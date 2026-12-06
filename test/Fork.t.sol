// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {Executor} from "../src/Executor.sol";
import {RpcUrls} from "./RpcUrls.sol";
import {IERC20, IUniswapV2Pair, IAavePool, IBalancerVault, IBalancerFeesCollector} from "../src/Interfaces.sol";

/// Runs the executor against the REAL deployed contracts on a local copy (fork) of Ethereum mainnet.
/// Nothing is sent to the network: forge reads state over RPC and executes everything locally.
///
///   FORK=true forge test --match-contract ForkTest -vv
///
/// A real profitable gap rarely exists at an arbitrary block, so the test makes one: it pushes the Uniswap V2
/// WBTC/WETH price up with a large swap, then lets the executor close the gap via Sushi or Uniswap V3.
/// The point is to prove the integration with each real lender and pool, and to measure gas, not to find profit.
contract ForkTest is Test {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address constant UNI_V2 = 0xBb2b8038a1640196FbE3e38816F3e67Cba72D940; // Uniswap V2 WBTC/WETH
    address constant SUSHI = 0xCEfF51756c56CeFFCA006cD410B03FFC46dd3a58; // SushiSwap WBTC/WETH
    address constant UNI_V3 = 0xCBCdF9626bC03E24f779434178A73a0B4bad62eD; // Uniswap V3 WBTC/WETH 0.3%
    address constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address constant BALANCER = 0xBA12222222228d8Ba445958a75a0704d566BF2C8;
    address constant AAVE = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;

    address constant OWNER = address(0xA11CE);
    address constant HOT = address(0xB0B);

    Executor ex;
    bool enabled;

    function setUp() public {
        enabled = vm.envOr("FORK", false);
        if (!enabled) return;
        vm.createSelectFork(RpcUrls.get("ETH_RPC_URL", "eth-mainnet", "https://ethereum-rpc.publicnode.com"));
        ex = new Executor(OWNER, HOT, MORPHO, BALANCER, AAVE);
        address[] memory pools = new address[](3);
        (pools[0], pools[1], pools[2]) = (UNI_V2, SUSHI, UNI_V3);
        address[] memory toks = new address[](1);
        toks[0] = WETH;
        vm.startPrank(OWNER);
        ex.setPools(pools, true);
        ex.setTokens(toks, true);
        vm.stopPrank();
    }

    modifier forkOnly() {
        vm.skip(!enabled);
        _;
    }

    // ------------------------------------------------------------------------------------------ helpers

    bool constant WBTC_IS_0 = WBTC < WETH; // true on mainnet: WBTC is token0 in all three pools

    function _hop(address pool, Executor.PoolKind kind, address tokenIn) internal pure returns (Executor.Hop memory) {
        bool in0 = (tokenIn == WBTC) == WBTC_IS_0;
        return Executor.Hop(pool, kind, in0, kind == Executor.PoolKind.V2 ? 30 : 0);
    }

    /// Swap `wethIn` WETH for WBTC on the Uniswap V2 pair, pushing its WBTC price up.
    function _push(uint256 wethIn) internal {
        address whale = address(0x5EED);
        deal(WETH, whale, wethIn);
        (uint112 r0, uint112 r1,) = IUniswapV2Pair(UNI_V2).getReserves();
        (uint256 rIn, uint256 rOut) = WBTC_IS_0 ? (uint256(r1), uint256(r0)) : (uint256(r0), uint256(r1));
        uint256 out = wethIn * 997 * rOut / (rIn * 1000 + wethIn * 997);
        vm.startPrank(whale);
        IERC20(WETH).transfer(UNI_V2, wethIn);
        IUniswapV2Pair(UNI_V2).swap(WBTC_IS_0 ? out : 0, WBTC_IS_0 ? 0 : out, whale, "");
        vm.stopPrank();
    }

    function _plan(Executor.Provider prov, uint256 amount, Executor.Hop[] memory hops)
        internal
        view
        returns (Executor.Plan memory)
    {
        return Executor.Plan(prov, WETH, amount, 1, uint64(vm.getBlockNumber()), hops);
    }

    /// Try sizes from 0.05 WETH, doubling, and keep the most profitable (each attempt is rolled back).
    function _bestSize(Executor.Hop[] memory hops) internal returns (uint256 best, uint256 bestProfit) {
        for (uint256 amt = 0.05 ether; amt <= 400 ether; amt *= 2) {
            uint256 snap = vm.snapshotState();
            Executor.Plan memory p = _plan(Executor.Provider.Morpho, amt, hops);
            vm.prank(HOT);
            try ex.execute(p) returns (uint256 profit) {
                if (profit > bestProfit) (best, bestProfit) = (amt, profit);
            } catch {}
            vm.revertToState(snap);
        }
    }

    /// Run the same plan through each lender; check the invariants and log gas.
    function _throughEachLender(string memory label, Executor.Hop[] memory hops) internal {
        (uint256 amt,) = _bestSize(hops);
        require(amt > 0, "no profitable size found after the push");
        address[3] memory lenders = [MORPHO, BALANCER, AAVE];
        string[3] memory names = ["Morpho", "Balancer V2", "Aave V3"];
        for (uint256 i; i < 3; ++i) {
            uint256 snap = vm.snapshotState();
            uint256 lenderBefore = IERC20(WETH).balanceOf(lenders[i]);
            Executor.Plan memory p = _plan(Executor.Provider(i), amt, hops);
            _coolAll(lenders[i], hops); // measure as a fresh transaction would: nothing pre-warmed by the test
            vm.prank(HOT);
            uint256 g = gasleft();
            uint256 profit = ex.execute(p);
            uint256 used = g - gasleft();
            assertEq(IERC20(WETH).balanceOf(OWNER), profit, "profit to owner");
            assertEq(IERC20(WETH).balanceOf(address(ex)), 0, "contract keeps nothing");
            assertEq(IERC20(WBTC).balanceOf(address(ex)), 0, "contract keeps nothing");
            assertGe(IERC20(WETH).balanceOf(lenders[i]), lenderBefore, "lender made whole");
            console2.log(label, names[i]);
            console2.log("  size (wei), profit (wei), execution gas:", amt, profit, used);
            vm.revertToState(snap);
        }
    }

    function _coolAll(address lender, Executor.Hop[] memory hops) internal {
        vm.cool(address(ex));
        vm.cool(lender);
        vm.cool(WETH);
        vm.cool(WBTC);
        // Aave's Pool and Morpho's/Balancer's tokens sit behind EIP-1967 proxies or call other contracts
        address impl = address(uint160(uint256(vm.load(lender, 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc))));
        if (impl != address(0)) vm.cool(impl);
        for (uint256 i; i < hops.length; ++i) {
            vm.cool(hops[i].pool);
        }
    }

    // ------------------------------------------------------------------------------------------ tests

    function test_fork_lender_fees() public forkOnly {
        uint256 aave = IAavePool(AAVE).FLASHLOAN_PREMIUM_TOTAL();
        address collector = IBalancerVault(BALANCER).getProtocolFeesCollector();
        uint256 bal = IBalancerFeesCollector(collector).getFlashLoanFeePercentage();
        console2.log("block", block.number);
        console2.log("Aave V3 flash-loan premium (bps):", aave);
        console2.log("Balancer V2 flash-loan fee (1e18 = 100%):", bal);
        console2.log("Morpho Blue: no fee by design (repays exactly the amount borrowed; checked in the lender test)");
    }

    function test_fork_v2_to_v2_each_lender() public forkOnly {
        _push(_pushSize());
        Executor.Hop[] memory h = new Executor.Hop[](2);
        h[0] = _hop(SUSHI, Executor.PoolKind.V2, WETH); // buy WBTC where it is now cheap
        h[1] = _hop(UNI_V2, Executor.PoolKind.V2, WBTC); // sell where we pushed it up
        _throughEachLender("V2 -> V2", h);
    }

    function test_fork_v3_to_v2_each_lender() public forkOnly {
        _push(_pushSize());
        Executor.Hop[] memory h = new Executor.Hop[](2);
        h[0] = _hop(UNI_V3, Executor.PoolKind.V3, WETH); // real V3 swap and callback
        h[1] = _hop(UNI_V2, Executor.PoolKind.V2, WBTC);
        _throughEachLender("V3 -> V2", h);
    }

    function test_fork_unprofitable_reverts() public forkOnly {
        // No push: the pools are already arbitraged against each other, so a round trip loses the fees.
        Executor.Hop[] memory h = new Executor.Hop[](2);
        h[0] = _hop(SUSHI, Executor.PoolKind.V2, WETH);
        h[1] = _hop(UNI_V2, Executor.PoolKind.V2, WBTC);
        Executor.Plan memory p = _plan(Executor.Provider.Morpho, 1 ether, h);
        vm.prank(HOT);
        vm.expectRevert();
        ex.execute(p);
    }

    /// A tenth of the Uniswap V2 pair's WETH: enough to open a gap of a few percent.
    function _pushSize() internal view returns (uint256) {
        (uint112 r0, uint112 r1,) = IUniswapV2Pair(UNI_V2).getReserves();
        return (WBTC_IS_0 ? uint256(r1) : uint256(r0)) / 10;
    }
}
