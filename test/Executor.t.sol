// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Executor} from "../src/Executor.sol";
import {
    MockERC20, MockV2Pair, MockV3Pool, MockMorpho, MockBalancerVault, MockAavePool
} from "./mocks/Mocks.sol";

contract ExecutorTest is Test {
    address constant OWNER = address(0xA11CE); // the cold wallet
    address constant HOT = address(0xB0B); // the executor key
    address constant ATTACKER = address(0xBAD);

    MockERC20 weth;
    MockERC20 wbtc;
    MockV2Pair cheap; // WBTC at 36 WETH
    MockV2Pair dear; // WBTC at 38 WETH
    MockMorpho morpho;
    MockBalancerVault vault;
    MockAavePool aave;
    Executor ex;

    function setUp() public {
        weth = new MockERC20("WETH", 18);
        wbtc = new MockERC20("WBTC", 8);
        cheap = _pair(50e8, 1800 ether);
        dear = _pair(50e8, 1900 ether);
        morpho = new MockMorpho();
        vault = new MockBalancerVault();
        aave = new MockAavePool();
        for (uint256 i; i < 3; ++i) {
            weth.mint([address(morpho), address(vault), address(aave)][i], 10_000 ether);
        }
        ex = new Executor(OWNER, HOT, address(morpho), address(vault), address(aave));
        address[] memory pools = new address[](2);
        (pools[0], pools[1]) = (address(cheap), address(dear));
        address[] memory toks = new address[](1);
        toks[0] = address(weth);
        vm.startPrank(OWNER);
        ex.setPools(pools, true);
        ex.setTokens(toks, true);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------------------------------ helpers

    function _pair(uint256 btc, uint256 eth) internal returns (MockV2Pair p) {
        p = new MockV2Pair(address(weth), address(wbtc), 30);
        wbtc.mint(address(p), btc);
        weth.mint(address(p), eth);
        p.sync();
    }

    /// Pools sort their tokens, so token0 is the lower address. Worked out here rather than by calling the pool:
    /// an external call while building arguments would consume a pending vm.prank / vm.expectRevert.
    function _isToken0(address tokenIn) internal view returns (bool) {
        address other = tokenIn == address(weth) ? address(wbtc) : address(weth);
        return tokenIn < other;
    }

    function _v2(MockV2Pair p, address tokenIn) internal view returns (Executor.Hop memory) {
        return Executor.Hop(address(p), Executor.PoolKind.V2, _isToken0(tokenIn), 30);
    }

    function _plan(Executor.Provider prov, uint256 amount, uint256 minProfit, Executor.Hop[] memory hops)
        internal
        view
        returns (Executor.Plan memory)
    {
        return Executor.Plan(prov, address(weth), amount, minProfit, uint64(vm.getBlockNumber()), hops);
    }

    function _arb() internal view returns (Executor.Hop[] memory h) {
        h = new Executor.Hop[](2);
        h[0] = _v2(cheap, address(weth)); // buy WBTC where it is cheap
        h[1] = _v2(dear, address(wbtc)); // sell it where it is dear
    }

    function _run(Executor.Plan memory p) internal returns (uint256) {
        vm.prank(HOT);
        return ex.execute(p);
    }

    // ------------------------------------------------------------------------------------------ the trade

    function test_profit_goes_to_owner_with_each_provider() public {
        address[3] memory lenders = [address(morpho), address(vault), address(aave)];
        for (uint256 i; i < 3; ++i) {
            uint256 snap = vm.snapshotState();
            uint256 lenderBefore = weth.balanceOf(lenders[i]);
            uint256 profit = _run(_plan(Executor.Provider(i), 5 ether, 1, _arb()));
            assertGt(profit, 0);
            assertEq(weth.balanceOf(OWNER), profit, "profit goes to the owner");
            assertEq(weth.balanceOf(address(ex)), 0, "nothing left in the contract");
            assertEq(wbtc.balanceOf(address(ex)), 0, "nothing left in the contract");
            uint256 expectedLender = lenderBefore + (i == 2 ? 5 ether * 5 / 10_000 : 0); // Aave premium 0.05%
            assertEq(weth.balanceOf(lenders[i]), expectedLender, "lender repaid exactly");
            vm.revertToState(snap);
        }
    }

    function test_premium_is_charged_by_aave_only() public {
        uint256 viaMorpho = _run(_plan(Executor.Provider.Morpho, 5 ether, 1, _arb()));
        setUp();
        uint256 viaAave = _run(_plan(Executor.Provider.AaveV3, 5 ether, 1, _arb()));
        assertEq(viaMorpho - viaAave, 5 ether * 5 / 10_000);
    }

    function test_balancer_fee_is_paid_when_set() public {
        vault.setFee(1e15); // 0.1%
        uint256 before = weth.balanceOf(address(vault));
        _run(_plan(Executor.Provider.BalancerV2, 5 ether, 1, _arb()));
        assertEq(weth.balanceOf(address(vault)), before + 5 ether / 1000);
    }

    function test_min_profit_is_enforced() public {
        Executor.Plan memory p = _plan(Executor.Provider.Morpho, 5 ether, 1000 ether, _arb());
        vm.prank(HOT);
        vm.expectPartialRevert(Executor.Unprofitable.selector);
        ex.execute(p);
        assertEq(weth.balanceOf(OWNER), 0);
    }

    function test_losing_route_reverts_and_changes_nothing() public {
        Executor.Hop[] memory h = new Executor.Hop[](2);
        h[0] = _v2(dear, address(weth)); // the wrong way round
        h[1] = _v2(cheap, address(wbtc));
        (uint112 c0, uint112 c1,) = cheap.getReserves();
        vm.prank(HOT);
        vm.expectRevert();
        ex.execute(_plan(Executor.Provider.Morpho, 5 ether, 0, h));
        (uint112 c0b, uint112 c1b,) = cheap.getReserves();
        assertEq(uint256(c0b), c0);
        assertEq(uint256(c1b), c1);
        assertEq(weth.balanceOf(address(morpho)), 10_000 ether, "lender untouched");
    }

    function test_v3_hop() public {
        // WBTC/WETH at 39 WETH per WBTC, 0.05% fee: buy on the cheap V2 pair, sell here.
        MockV3Pool v3 = _v3(39);
        Executor.Hop[] memory h = new Executor.Hop[](2);
        h[0] = _v2(cheap, address(weth));
        h[1] = Executor.Hop(address(v3), Executor.PoolKind.V3, _isToken0(address(wbtc)), 0);
        uint256 profit = _run(_plan(Executor.Provider.AaveV3, 5 ether, 1, h));
        assertGt(profit, 0);
        assertEq(wbtc.balanceOf(address(ex)), 0);
    }

    function test_v3_partial_fill_reverts() public {
        MockV3Pool v3 = _v3(39);
        v3.setCapIn(1e6); // takes only 0.01 WBTC of the input
        Executor.Hop[] memory h = new Executor.Hop[](2);
        h[0] = _v2(cheap, address(weth));
        h[1] = Executor.Hop(address(v3), Executor.PoolKind.V3, _isToken0(address(wbtc)), 0);
        vm.prank(HOT);
        vm.expectRevert(Executor.PartialFill.selector);
        ex.execute(_plan(Executor.Provider.Morpho, 5 ether, 0, h));
    }

    function _v3(uint256 wethPerBtc) internal returns (MockV3Pool v3) {
        // price as token1 per token0 in raw units: WETH(1e18) per WBTC(1e8)
        bool btcIs0 = address(wbtc) < address(weth);
        v3 = btcIs0
            ? new MockV3Pool(address(wbtc), address(weth), wethPerBtc * 1e10, 1, 500)
            : new MockV3Pool(address(wbtc), address(weth), 1, wethPerBtc * 1e10, 500);
        wbtc.mint(address(v3), 1000e8);
        weth.mint(address(v3), 100_000 ether);
        address[] memory pools = new address[](1);
        pools[0] = address(v3);
        vm.prank(OWNER);
        ex.setPools(pools, true);
    }

    // ------------------------------------------------------------------------------------------ who may do what

    function test_only_executor_can_trade() public {
        Executor.Plan memory p = _plan(Executor.Provider.Morpho, 5 ether, 1, _arb());
        vm.prank(ATTACKER);
        vm.expectRevert(Executor.NotExecutor.selector);
        ex.execute(p);
        vm.prank(OWNER); // not even the owner: the owner key stays cold
        vm.expectRevert(Executor.NotExecutor.selector);
        ex.execute(p);
    }

    function test_pause_rules() public {
        vm.prank(HOT);
        ex.setPaused(true); // the hot key can pull the kill switch
        vm.prank(HOT);
        vm.expectRevert(Executor.IsPaused.selector);
        ex.execute(_plan(Executor.Provider.Morpho, 5 ether, 1, _arb()));
        vm.prank(HOT);
        vm.expectRevert(Executor.NotOwner.selector); // ...but cannot release it
        ex.setPaused(false);
        vm.prank(ATTACKER);
        vm.expectRevert(Executor.NotOwner.selector);
        ex.setPaused(true);
        vm.prank(OWNER);
        ex.setPaused(false);
        _run(_plan(Executor.Provider.Morpho, 5 ether, 1, _arb()));
    }

    function test_allowlists() public {
        MockV2Pair other = _pair(50e8, 1900 ether);
        Executor.Hop[] memory h = _arb();
        h[1] = _v2(other, address(wbtc));
        vm.prank(HOT);
        vm.expectRevert(abi.encodeWithSelector(Executor.PoolNotAllowed.selector, address(other)));
        ex.execute(_plan(Executor.Provider.Morpho, 5 ether, 1, h));

        Executor.Plan memory p = _plan(Executor.Provider.Morpho, 5e8, 1, _arb());
        p.token = address(wbtc);
        vm.prank(HOT);
        vm.expectRevert(abi.encodeWithSelector(Executor.TokenNotAllowed.selector, address(wbtc)));
        ex.execute(p);
    }

    function test_plan_expires() public {
        Executor.Plan memory p = _plan(Executor.Provider.Morpho, 5 ether, 1, _arb());
        vm.roll(block.number + 1);
        vm.prank(HOT);
        vm.expectRevert(Executor.Expired.selector);
        ex.execute(p);
    }

    function test_bad_routes() public {
        Executor.Hop[] memory open = new Executor.Hop[](1);
        open[0] = _v2(cheap, address(weth)); // ends in WBTC
        Executor.Hop[] memory wrongToken = _arb();
        wrongToken[0] = _v2(cheap, address(wbtc)); // first hop does not take WETH
        Executor.Hop[] memory none = new Executor.Hop[](0);
        Executor.Hop[] memory tooMany = new Executor.Hop[](5);
        for (uint256 i; i < 5; ++i) {
            tooMany[i] = _v2(cheap, address(weth));
        }
        Executor.Hop[][4] memory cases = [open, wrongToken, none, tooMany];
        for (uint256 i; i < 4; ++i) {
            vm.prank(HOT);
            vm.expectRevert(Executor.BadRoute.selector);
            ex.execute(_plan(Executor.Provider.Morpho, 5 ether, 0, cases[i]));
        }
        vm.prank(HOT);
        vm.expectRevert(Executor.BadRoute.selector);
        ex.execute(_plan(Executor.Provider.Morpho, 0, 0, _arb()));
    }

    function test_missing_provider() public {
        Executor e2 = new Executor(OWNER, HOT, address(0), address(vault), address(aave));
        address[] memory pools = new address[](2);
        (pools[0], pools[1]) = (address(cheap), address(dear));
        address[] memory toks = new address[](1);
        toks[0] = address(weth);
        vm.startPrank(OWNER);
        e2.setPools(pools, true);
        e2.setTokens(toks, true);
        vm.stopPrank();
        vm.prank(HOT);
        vm.expectRevert(Executor.ProviderUnavailable.selector);
        e2.execute(_plan(Executor.Provider.Morpho, 5 ether, 1, _arb()));
    }

    // ------------------------------------------------------------------------------------------ spoofed callbacks

    function test_callbacks_refuse_strangers() public {
        bytes memory data = abi.encode(_plan(Executor.Provider.Morpho, 5 ether, 0, _arb()));
        vm.startPrank(ATTACKER);
        vm.expectRevert(Executor.BadCaller.selector);
        ex.onMorphoFlashLoan(5 ether, data);
        vm.expectRevert(Executor.BadCaller.selector);
        ex.receiveFlashLoan(new address[](1), new uint256[](1), new uint256[](1), data);
        vm.expectRevert(Executor.BadCaller.selector);
        ex.executeOperation(address(weth), 5 ether, 0, address(ex), data);
        vm.expectRevert(Executor.BadCaller.selector);
        ex.uniswapV3SwapCallback(1, 0, "");
        vm.stopPrank();
    }

    function test_provider_calling_back_outside_execute_is_refused() public {
        bytes memory data = abi.encode(_plan(Executor.Provider.Morpho, 5 ether, 0, _arb()));
        vm.prank(address(morpho));
        vm.expectRevert(Executor.NotActive.selector);
        ex.onMorphoFlashLoan(5 ether, data);
    }

    function test_someone_elses_balancer_loan_to_us_is_refused() public {
        // The real Vault lets anyone name any recipient. A loan we did not ask for must not run a route.
        address[] memory t = new address[](1);
        uint256[] memory a = new uint256[](1);
        (t[0], a[0]) = (address(weth), 5 ether);
        bytes memory data = abi.encode(_plan(Executor.Provider.BalancerV2, 5 ether, 0, _arb()));
        vm.prank(ATTACKER);
        vm.expectRevert(Executor.NotActive.selector);
        vault.flashLoan(address(ex), t, a, data);
    }

    function test_someone_elses_aave_loan_to_us_is_refused() public {
        bytes memory data = abi.encode(_plan(Executor.Provider.AaveV3, 5 ether, 0, _arb()));
        vm.prank(ATTACKER);
        vm.expectRevert(Executor.BadCaller.selector); // initiator is the attacker, not the executor contract
        aave.flashLoanSimple(address(ex), address(weth), 5 ether, data, 0);
    }

    // ------------------------------------------------------------------------------------------ owner functions

    function test_owner_functions() public {
        vm.prank(ATTACKER);
        vm.expectRevert(Executor.NotOwner.selector);
        ex.setExecutor(ATTACKER);
        vm.prank(ATTACKER);
        vm.expectRevert(Executor.NotOwner.selector);
        ex.rescue(address(weth), 1);
        vm.prank(HOT);
        vm.expectRevert(Executor.NotOwner.selector);
        ex.setPools(new address[](0), true);

        weth.mint(address(ex), 3 ether); // sent by mistake
        vm.prank(OWNER);
        ex.rescue(address(weth), 3 ether);
        assertEq(weth.balanceOf(OWNER), 3 ether, "rescue only ever pays the owner");

        address next = address(0xC01D);
        vm.prank(OWNER);
        ex.transferOwnership(next);
        assertEq(ex.owner(), OWNER, "two-step: nothing changes until accepted");
        vm.prank(ATTACKER);
        vm.expectRevert(Executor.NotOwner.selector);
        ex.acceptOwnership();
        vm.prank(next);
        ex.acceptOwnership();
        assertEq(ex.owner(), next);
    }

    function test_usdt_style_token() public {
        weth.setStrictApprove(true);
        _run(_plan(Executor.Provider.Morpho, 5 ether, 1, _arb()));
        _run(_plan(Executor.Provider.AaveV3, 1 ether, 0, _arb()));
        assertEq(weth.balanceOf(address(ex)), 0);
    }

    // ------------------------------------------------------------------------------------------ fuzz

    /// For any size and any second-pool price: either the owner gains at least minProfit and every pool and lender
    /// ends whole with nothing left in the contract, or the transaction reverts and nothing changed at all.
    function testFuzz_profit_or_nothing(uint256 amount, uint256 dearWeth, uint8 prov, uint256 minProfit) public {
        amount = bound(amount, 1e12, 500 ether);
        dearWeth = bound(dearWeth, 1500 ether, 2200 ether);
        minProfit = bound(minProfit, 0, 2 ether);
        dear = _pair(50e8, dearWeth);
        address[] memory pools = new address[](1);
        pools[0] = address(dear);
        vm.prank(OWNER);
        ex.setPools(pools, true);
        Executor.Provider p = Executor.Provider(prov % 3);
        address lender = [address(morpho), address(vault), address(aave)][prov % 3];
        uint256 lenderBefore = weth.balanceOf(lender);
        uint256 poolsBefore = weth.balanceOf(address(cheap)) + weth.balanceOf(address(dear));

        vm.prank(HOT);
        try ex.execute(_plan(p, amount, minProfit, _arb())) returns (uint256 profit) {
            assertGe(profit, minProfit);
            assertEq(weth.balanceOf(OWNER), profit);
            assertEq(weth.balanceOf(address(ex)), 0);
            assertEq(wbtc.balanceOf(address(ex)), 0);
            assertGe(weth.balanceOf(lender), lenderBefore);
        } catch {
            assertEq(weth.balanceOf(OWNER), 0);
            assertEq(weth.balanceOf(lender), lenderBefore);
            assertEq(weth.balanceOf(address(cheap)) + weth.balanceOf(address(dear)), poolsBefore);
        }
    }
}
