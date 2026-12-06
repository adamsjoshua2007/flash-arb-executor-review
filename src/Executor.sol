// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20, IUniswapV2Pair, IUniswapV3Pool, IMorpho, IBalancerVault, IAavePool} from "./Interfaces.sol";

/// @title Executor
/// @notice Flash-loan-funded closed-route arbitrage, all inside one transaction.
///
/// Safety properties (each one has a test):
///  1. Only the executor key can start a trade; only the owner can change settings or withdraw.
///  2. The contract holds no funds between transactions: the loan supplies the capital and the profit is sent to the
///     owner in the same transaction.
///  3. The transaction reverts unless the start token's balance grew by at least `minProfit` after repaying the loan
///     (which also means a failed trade can never leave the lender unpaid).
///  4. Every pool and the start token must be allowlisted by the owner; the route must start and end in that token.
///  5. Provider callbacks run only from the provider's own contract, only while this contract's own `execute` is in
///     progress, and only with the exact plan `execute` sent. The V3 swap callback runs only from the pool being swapped.
///  6. A plan expires after `maxBlock`, so a delayed transaction cannot land on a stale price.
contract Executor {
    enum Provider {
        Morpho,
        BalancerV2,
        AaveV3
    }

    enum PoolKind {
        V2,
        V3
    }

    struct Hop {
        address pool;
        PoolKind kind;
        bool zeroForOne; // true: token0 in, token1 out
        uint16 v2FeeBps; // V2 only: the pair's swap fee (30 for Uniswap V2 and Sushi); ignored for V3
    }

    struct Plan {
        Provider provider;
        address token; // borrowed, and the start and end of the route
        uint256 amount; // borrowed amount (raw units)
        uint256 minProfit; // revert unless the token balance grows by at least this (raw units), after repayment
        uint64 maxBlock; // revert if included after this block
        Hop[] hops;
    }

    uint160 internal constant MIN_SQRT_RATIO_PLUS_ONE = 4295128740;
    uint160 internal constant MAX_SQRT_RATIO_MINUS_ONE = 1461446703485210103287273052203988822378723970341;
    uint256 public constant MAX_HOPS = 4;
    uint256 private constant IDLE = 1;
    uint256 private constant ACTIVE = 2;

    address public immutable morpho;
    address public immutable balancerVault;
    address public immutable aavePool;

    address public owner;
    address public pendingOwner;
    address public executor;
    bool public paused;
    mapping(address => bool) public poolAllowed;
    mapping(address => bool) public tokenAllowed;

    uint256 private _state = IDLE;
    bytes32 private _planHash; // the plan the current execute() sent to the provider
    address private _v3Pool; // the only address allowed to call uniswapV3SwapCallback, for one swap at a time

    event Executed(address indexed token, Provider provider, uint256 amount, uint256 profit);
    event ExecutorSet(address executor);
    event PausedSet(bool paused);
    event PoolSet(address pool, bool allowed);
    event TokenSet(address token, bool allowed);
    event OwnershipTransferStarted(address pendingOwner);
    event OwnershipTransferred(address owner);

    error NotOwner();
    error NotExecutor();
    error IsPaused();
    error Reentrant();
    error NotActive();
    error BadCaller();
    error Expired();
    error BadRoute();
    error PartialFill();
    error ProviderUnavailable();
    error PoolNotAllowed(address pool);
    error TokenNotAllowed(address token);
    error Unprofitable(uint256 balanceBefore, uint256 balanceAfter, uint256 minProfit);
    error TokenCallFailed(address token);

    constructor(address owner_, address executor_, address morpho_, address balancerVault_, address aavePool_) {
        if (owner_ == address(0)) revert NotOwner();
        owner = owner_;
        executor = executor_;
        morpho = morpho_;
        balancerVault = balancerVault_;
        aavePool = aavePool_;
        emit OwnershipTransferred(owner_);
        emit ExecutorSet(executor_);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ============================================================================================ trade

    /// @notice Borrow `p.amount` of `p.token`, run the route, repay, and send the profit to the owner.
    function execute(Plan calldata p) external returns (uint256 profit) {
        if (msg.sender != executor) revert NotExecutor();
        if (paused) revert IsPaused();
        if (_state != IDLE) revert Reentrant();
        if (block.number > p.maxBlock) revert Expired();
        if (!tokenAllowed[p.token]) revert TokenNotAllowed(p.token);
        uint256 n = p.hops.length;
        if (n == 0 || n > MAX_HOPS || p.amount == 0 || p.amount > uint256(type(int256).max)) revert BadRoute();
        for (uint256 i; i < n; ++i) {
            if (!poolAllowed[p.hops[i].pool]) revert PoolNotAllowed(p.hops[i].pool);
        }

        uint256 before = IERC20(p.token).balanceOf(address(this));
        bytes memory data = abi.encode(p);
        _state = ACTIVE;
        _planHash = keccak256(data);

        if (p.provider == Provider.Morpho) {
            if (morpho == address(0)) revert ProviderUnavailable();
            IMorpho(morpho).flashLoan(p.token, p.amount, data);
        } else if (p.provider == Provider.BalancerV2) {
            if (balancerVault == address(0)) revert ProviderUnavailable();
            address[] memory tokens = new address[](1);
            uint256[] memory amounts = new uint256[](1);
            tokens[0] = p.token;
            amounts[0] = p.amount;
            IBalancerVault(balancerVault).flashLoan(address(this), tokens, amounts, data);
        } else {
            if (aavePool == address(0)) revert ProviderUnavailable();
            IAavePool(aavePool).flashLoanSimple(address(this), p.token, p.amount, data, 0);
        }

        _state = IDLE;
        _planHash = bytes32(0);

        uint256 afterBal = IERC20(p.token).balanceOf(address(this));
        if (afterBal < before + p.minProfit) revert Unprofitable(before, afterBal, p.minProfit);
        profit = afterBal - before;
        if (profit > 0) _transfer(p.token, owner, profit);
        emit Executed(p.token, p.provider, p.amount, profit);
    }

    // ============================================================================================ provider callbacks

    /// Morpho Blue. Morpho pulls `assets` back with transferFrom after this returns.
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        if (msg.sender != morpho || morpho == address(0)) revert BadCaller();
        Plan memory p = _begin(data);
        if (assets != p.amount) revert BadRoute();
        _route(p);
        _approve(p.token, morpho, assets);
    }

    /// Balancer V2. Anyone can ask the Vault to call this with any data, hence the ACTIVE + plan-hash checks.
    function receiveFlashLoan(
        address[] calldata tokens,
        uint256[] calldata amounts,
        uint256[] calldata fees,
        bytes calldata data
    ) external {
        if (msg.sender != balancerVault || balancerVault == address(0)) revert BadCaller();
        Plan memory p = _begin(data);
        if (tokens.length != 1 || tokens[0] != p.token || amounts[0] != p.amount) revert BadRoute();
        _route(p);
        _transfer(p.token, balancerVault, amounts[0] + fees[0]);
    }

    /// Aave V3. The Pool pulls amount + premium with transferFrom after this returns true.
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata data)
        external
        returns (bool)
    {
        if (msg.sender != aavePool || aavePool == address(0) || initiator != address(this)) revert BadCaller();
        Plan memory p = _begin(data);
        if (asset != p.token || amount != p.amount) revert BadRoute();
        _route(p);
        _approve(p.token, aavePool, amount + premium);
        return true;
    }

    /// Uniswap V3 swap callback: pay the pool what it is owed. Only the pool being swapped can call it.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        address pool = _v3Pool;
        if (pool == address(0) || msg.sender != pool) revert BadCaller();
        if (amount0Delta > 0) _transfer(IUniswapV3Pool(pool).token0(), pool, uint256(amount0Delta));
        if (amount1Delta > 0) _transfer(IUniswapV3Pool(pool).token1(), pool, uint256(amount1Delta));
    }

    function _begin(bytes calldata data) private view returns (Plan memory) {
        if (_state != ACTIVE || keccak256(data) != _planHash) revert NotActive();
        return abi.decode(data, (Plan));
    }

    // ============================================================================================ the route

    function _route(Plan memory p) private {
        address token = p.token;
        uint256 amount = p.amount;
        for (uint256 i; i < p.hops.length; ++i) {
            Hop memory h = p.hops[i];
            address t0;
            address t1;
            if (h.kind == PoolKind.V2) {
                t0 = IUniswapV2Pair(h.pool).token0();
                t1 = IUniswapV2Pair(h.pool).token1();
            } else {
                t0 = IUniswapV3Pool(h.pool).token0();
                t1 = IUniswapV3Pool(h.pool).token1();
            }
            if ((h.zeroForOne ? t0 : t1) != token) revert BadRoute();
            amount = h.kind == PoolKind.V2 ? _swapV2(h, amount) : _swapV3(h, amount);
            token = h.zeroForOne ? t1 : t0;
        }
        if (token != p.token) revert BadRoute();
    }

    /// Uniswap V2 getAmountOut, then pay the pair first and ask for the output (the pair checks x·y=k with the fee).
    function _swapV2(Hop memory h, uint256 amountIn) private returns (uint256 out) {
        if (h.v2FeeBps >= 10_000) revert BadRoute();
        (uint112 r0, uint112 r1,) = IUniswapV2Pair(h.pool).getReserves();
        (uint256 rIn, uint256 rOut) = h.zeroForOne ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        uint256 inWithFee = amountIn * (10_000 - h.v2FeeBps);
        out = (inWithFee * rOut) / (rIn * 10_000 + inWithFee);
        if (out == 0) revert BadRoute();
        address tokenIn = h.zeroForOne ? IUniswapV2Pair(h.pool).token0() : IUniswapV2Pair(h.pool).token1();
        _transfer(tokenIn, h.pool, amountIn);
        IUniswapV2Pair(h.pool).swap(h.zeroForOne ? 0 : out, h.zeroForOne ? out : 0, address(this), "");
    }

    /// Uniswap V3 exact-input swap with no price limit; reverts if the pool cannot take the whole input.
    function _swapV3(Hop memory h, uint256 amountIn) private returns (uint256 out) {
        _v3Pool = h.pool;
        (int256 a0, int256 a1) = IUniswapV3Pool(h.pool).swap(
            address(this),
            h.zeroForOne,
            int256(amountIn),
            h.zeroForOne ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE,
            ""
        );
        _v3Pool = address(0);
        (int256 paid, int256 got) = h.zeroForOne ? (a0, a1) : (a1, a0);
        if (paid != int256(amountIn) || got >= 0) revert PartialFill();
        out = uint256(-got);
    }

    // ============================================================================================ owner settings

    function setExecutor(address e) external onlyOwner {
        executor = e;
        emit ExecutorSet(e);
    }

    /// The owner can pause and unpause; the executor can only pause (a kill switch on the hot machine).
    function setPaused(bool p) external {
        if (msg.sender != owner && !(msg.sender == executor && p)) revert NotOwner();
        paused = p;
        emit PausedSet(p);
    }

    function setPools(address[] calldata pools, bool allowed) external onlyOwner {
        for (uint256 i; i < pools.length; ++i) {
            poolAllowed[pools[i]] = allowed;
            emit PoolSet(pools[i], allowed);
        }
    }

    function setTokens(address[] calldata tokens, bool allowed) external onlyOwner {
        for (uint256 i; i < tokens.length; ++i) {
            tokenAllowed[tokens[i]] = allowed;
            emit TokenSet(tokens[i], allowed);
        }
    }

    function transferOwnership(address next) external onlyOwner {
        pendingOwner = next;
        emit OwnershipTransferStarted(next);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        owner = msg.sender;
        pendingOwner = address(0);
        emit OwnershipTransferred(msg.sender);
    }

    /// Anything left in the contract (dust, or tokens sent to it by mistake) can only go to the owner.
    function rescue(address token, uint256 amount) external onlyOwner {
        _transfer(token, owner, amount);
    }

    // ============================================================================================ token calls

    /// Works with tokens that return nothing (e.g. USDT) as well as those returning bool.
    function _call(address token, bytes memory data) private {
        (bool ok, bytes memory ret) = token.call(data);
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool))) || token.code.length == 0) revert TokenCallFailed(token);
    }

    function _transfer(address token, address to, uint256 amount) private {
        _call(token, abi.encodeCall(IERC20.transfer, (to, amount)));
    }

    /// Sets an exact allowance, resetting to zero first for tokens that refuse a non-zero to non-zero change.
    function _approve(address token, address spender, uint256 amount) private {
        if (IERC20(token).allowance(address(this), spender) != 0) {
            _call(token, abi.encodeCall(IERC20.approve, (spender, 0)));
        }
        _call(token, abi.encodeCall(IERC20.approve, (spender, amount)));
    }
}
