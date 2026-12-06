// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// Test doubles that follow the real protocols' rules closely enough to exercise every executor path offline:
/// a real constant-product V2 pair (with its k check), a fixed-rate V3 pool that uses the real callback pattern,
/// and three lenders that lend, call back and collect exactly as Morpho Blue, Balancer V2 and Aave V3 do.

contract MockERC20 {
    string public name;
    uint8 public immutable decimals;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    bool public strictApprove; // like USDT: refuses a non-zero to non-zero allowance change

    constructor(string memory n, uint8 d) {
        name = n;
        decimals = d;
    }

    function setStrictApprove(bool s) external {
        strictApprove = s;
    }

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address from, address to, uint256 a) external returns (bool) {
        allowance[from][msg.sender] -= a;
        balanceOf[from] -= a;
        balanceOf[to] += a;
        return true;
    }

    function approve(address s, uint256 a) external returns (bool) {
        require(!strictApprove || a == 0 || allowance[msg.sender][s] == 0, "USDT-style approve");
        allowance[msg.sender][s] = a;
        return true;
    }
}

contract MockV2Pair {
    address public immutable token0;
    address public immutable token1;
    uint112 private r0;
    uint112 private r1;
    uint256 public immutable feeBps;

    constructor(address a, address b, uint256 fee) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        feeBps = fee;
    }

    function sync() external {
        r0 = uint112(MockERC20(token0).balanceOf(address(this)));
        r1 = uint112(MockERC20(token1).balanceOf(address(this)));
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (r0, r1, uint32(block.timestamp));
    }

    /// Uniswap V2 swap: send the outputs, then require (balance − fee on input) to keep x·y ≥ k.
    function swap(uint256 out0, uint256 out1, address to, bytes calldata) external {
        require(out0 > 0 || out1 > 0, "INSUFFICIENT_OUTPUT");
        require(out0 < r0 && out1 < r1, "INSUFFICIENT_LIQUIDITY");
        if (out0 > 0) MockERC20(token0).transfer(to, out0);
        if (out1 > 0) MockERC20(token1).transfer(to, out1);
        uint256 b0 = MockERC20(token0).balanceOf(address(this));
        uint256 b1 = MockERC20(token1).balanceOf(address(this));
        uint256 in0 = b0 > r0 - out0 ? b0 - (r0 - out0) : 0;
        uint256 in1 = b1 > r1 - out1 ? b1 - (r1 - out1) : 0;
        require(in0 > 0 || in1 > 0, "INSUFFICIENT_INPUT");
        uint256 a0 = b0 * 10_000 - in0 * feeBps;
        uint256 a1 = b1 * 10_000 - in1 * feeBps;
        require(a0 * a1 >= uint256(r0) * r1 * 1e8, "K");
        r0 = uint112(b0);
        r1 = uint112(b1);
    }
}

interface IV3Callback {
    function uniswapV3SwapCallback(int256, int256, bytes calldata) external;
}

/// Fixed price (token1 per token0 = num/den) after a fee; sends the output, calls back, checks it was paid.
/// `capIn` > 0 makes it take only part of the input (as a real pool does when it runs out of liquidity).
contract MockV3Pool {
    address public immutable token0;
    address public immutable token1;
    uint256 public num;
    uint256 public den;
    uint256 public feePips;
    uint256 public capIn;

    constructor(address a, address b, uint256 n, uint256 d, uint256 fee) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        (num, den, feePips) = (n, d, fee);
    }

    function setCapIn(uint256 c) external {
        capIn = c;
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 a0, int256 a1)
    {
        uint256 inAmt = uint256(amountSpecified);
        if (capIn > 0 && inAmt > capIn) inAmt = capIn;
        uint256 afterFee = inAmt * (1_000_000 - feePips) / 1_000_000;
        uint256 out = zeroForOne ? afterFee * num / den : afterFee * den / num;
        (address tin, address tout) = zeroForOne ? (token0, token1) : (token1, token0);
        MockERC20(tout).transfer(recipient, out);
        uint256 before = MockERC20(tin).balanceOf(address(this));
        (a0, a1) = zeroForOne ? (int256(inAmt), -int256(out)) : (-int256(out), int256(inAmt));
        IV3Callback(msg.sender).uniswapV3SwapCallback(a0, a1, data);
        require(MockERC20(tin).balanceOf(address(this)) >= before + inAmt, "IIA");
    }
}

interface IMorphoCb {
    function onMorphoFlashLoan(uint256, bytes calldata) external;
}

contract MockMorpho {
    function flashLoan(address token, uint256 assets, bytes calldata data) external {
        MockERC20(token).transfer(msg.sender, assets);
        IMorphoCb(msg.sender).onMorphoFlashLoan(assets, data);
        MockERC20(token).transferFrom(msg.sender, address(this), assets);
    }
}

interface IBalancerCb {
    function receiveFlashLoan(address[] calldata, uint256[] calldata, uint256[] calldata, bytes calldata) external;
}

/// Like the real Vault, anyone may name any recipient: the executor must refuse loans it did not ask for.
contract MockBalancerVault {
    uint256 public feeWad; // fee as a fraction of 1e18

    function setFee(uint256 f) external {
        feeWad = f;
    }

    function flashLoan(address recipient, address[] calldata tokens, uint256[] calldata amounts, bytes calldata userData)
        external
    {
        uint256[] memory fees = new uint256[](tokens.length);
        uint256[] memory before = new uint256[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            before[i] = MockERC20(tokens[i]).balanceOf(address(this));
            fees[i] = amounts[i] * feeWad / 1e18;
            MockERC20(tokens[i]).transfer(recipient, amounts[i]);
        }
        IBalancerCb(recipient).receiveFlashLoan(tokens, amounts, fees, userData);
        for (uint256 i; i < tokens.length; ++i) {
            require(MockERC20(tokens[i]).balanceOf(address(this)) >= before[i] + fees[i], "BAL#602");
        }
    }
}

interface IAaveCb {
    function executeOperation(address, uint256, uint256, address, bytes calldata) external returns (bool);
}

contract MockAavePool {
    uint128 public FLASHLOAN_PREMIUM_TOTAL = 5; // bps, as on Aave V3

    function flashLoanSimple(address receiver, address asset, uint256 amount, bytes calldata params, uint16) external {
        uint256 premium = amount * FLASHLOAN_PREMIUM_TOTAL / 10_000;
        MockERC20(asset).transfer(receiver, amount);
        require(IAaveCb(receiver).executeOperation(asset, amount, premium, msg.sender, params), "callback false");
        MockERC20(asset).transferFrom(receiver, address(this), amount + premium);
    }
}
