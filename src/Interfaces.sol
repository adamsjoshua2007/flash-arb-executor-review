// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// Minimal interfaces for the external contracts the executor talks to. Signatures follow each protocol's
/// deployed contracts; the fork tests call the real deployments to confirm them.

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
}

interface IUniswapV2Pair {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

interface IUniswapV3Pool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

/// Morpho Blue: fee-free flash loans of any token the Morpho contract holds. Pulls repayment with transferFrom.
interface IMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

/// Balancer V2 Vault: flash loans of any token it holds; repayment (amount + fee) must be transferred back.
interface IBalancerVault {
    function flashLoan(address recipient, address[] calldata tokens, uint256[] calldata amounts, bytes calldata userData)
        external;
    function getProtocolFeesCollector() external view returns (address);
}

interface IBalancerFeesCollector {
    function getFlashLoanFeePercentage() external view returns (uint256);
}

/// Aave V3 Pool: flashLoanSimple; pulls amount + premium with transferFrom after executeOperation returns true.
interface IAavePool {
    function flashLoanSimple(address receiverAddress, address asset, uint256 amount, bytes calldata params, uint16 referralCode)
        external;
    function FLASHLOAN_PREMIUM_TOTAL() external view returns (uint128);
}
