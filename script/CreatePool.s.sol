// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IPoolInitializer_v4} from "@uniswap/v4-periphery/src/interfaces/IPoolInitializer_v4.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";

import {BatchDistributeHook} from "../src/BatchDistributeHook.sol";

interface IChainlinkFeed {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/**
 * Creates the native ETH / USDC pool (fee 3000, tick spacing 60) on the live BatchDistributeHook on
 * Base and mints a full-range position of about $5 ETH + $5 USDC to the signer.
 *
 * Every Phase 0 check is re-run on-chain and the script reverts if any fail. The starting price is
 * the hookless ETH/USDC 3000/60 pool's, read in the same run, and must be within 1% of Chainlink.
 *
 * Approvals are exact: USDC -> Permit2 for amount1Max, and Permit2 -> PositionManager for amount1Max
 * expiring in 30 minutes. Unused ETH is swept back to the signer in the same transaction.
 *
 * Simulate:  forge script script/CreatePool.s.sol:CreatePoolScript --rpc-url base -vvv
 * Broadcast: add --broadcast (only with LP's go)
 */
contract CreatePoolScript is Script {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 internal constant BASE_CHAIN_ID = 8453;

    IPoolManager internal constant POOL_MANAGER = IPoolManager(0x498581fF718922c3f8e6A244956aF099B2652b2b);
    IPositionManager internal constant POSM = IPositionManager(0x7C5f5A4bBd8fD63184577525326123B519429bDc);
    IAllowanceTransfer internal constant PERMIT2 = IAllowanceTransfer(0x000000000022D473030F116dDEE9F6B43aC78BA3);
    BatchDistributeHook internal constant HOOK = BatchDistributeHook(payable(0x2aB86A34661C0629C62A0f1980c96D41Ea471010));
    address internal constant SPRAAY = 0x4B1d57EBFaBDF3F21F30f210a1d95f649E9edD4c;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    IChainlinkFeed internal constant ETH_USD_FEED = IChainlinkFeed(0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70);
    address internal constant EXPECTED_SIGNER = 0x867c6c5487Ea8504010B776a7a1475751F1b40a1;

    uint24 internal constant FEE = 3000;
    int24 internal constant TICK_SPACING = 60;

    uint256 internal constant USDC_PER_SIDE = 5e6; // $5 of USDC (6 decimals)
    uint256 internal constant SLACK_PCT = 2; // amount0Max / amount1Max are 2% above the computed amounts
    uint256 internal constant MAX_PRICE_DEVIATION_BPS = 100; // 1% vs Chainlink
    uint256 internal constant MAX_FEED_AGE = 1 hours;
    uint256 internal constant GAS_RESERVE = 0.0003 ether;
    uint256 internal constant PROOF_USDC = 0.01e6; // kept back for the Phase 3 proof
    uint256 internal constant MINT_DEADLINE = 10 minutes;
    uint256 internal constant PERMIT2_EXPIRY = 30 minutes;

    struct Plan {
        PoolKey key;
        PoolId id;
        uint160 sqrtPriceX96;
        int24 expectedTick;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint256 amount0;
        uint256 amount1;
        uint128 amount0Max;
        uint128 amount1Max;
        uint256 poolUsd8;
        uint256 feedUsd8;
    }

    struct Result {
        PoolId id;
        uint160 sqrtPriceX96;
        uint256 tokenId;
        uint128 liquidity;
        uint256 ethUsed;
        uint256 usdcUsed;
        uint128 amount0Max;
        uint128 amount1Max;
    }

    function run() external returns (Result memory result) {
        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address signer = vm.addr(key);
        require(signer == EXPECTED_SIGNER, "CreatePool: unexpected signer");

        Plan memory plan = buildPlan(signer);
        vm.startBroadcast(key);
        result = _execute(plan, signer);
        vm.stopBroadcast();
        _verifyAfter(plan, result);
        _logResult(result);
    }

    /// @notice Same flow, broadcasting as `signer` without a key. Used by the fork test.
    function runAs(address signer) external returns (Result memory result) {
        Plan memory plan = buildPlan(signer);
        vm.startBroadcast(signer);
        result = _execute(plan, signer);
        vm.stopBroadcast();
        _verifyAfter(plan, result);
        _logResult(result);
    }

    function poolKey() public pure returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(USDC),
            fee: FEE,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(address(HOOK))
        });
    }

    function referenceKey() public pure returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(USDC),
            fee: FEE,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(address(0))
        });
    }

    /// @notice Re-runs the Phase 0 checks on-chain and computes the mint. Reverts if any check fails.
    function buildPlan(address signer) public view returns (Plan memory p) {
        require(block.chainid == BASE_CHAIN_ID, "CreatePool: not Base");

        // Hook and periphery
        require(HOOK.isOperator(signer), "CreatePool: signer not operator");
        require(HOOK.owner() == signer, "CreatePool: signer not owner");
        require(address(HOOK.spraay()) == SPRAAY, "CreatePool: hook spraay mismatch");
        require(address(POSM).code.length > 0, "CreatePool: no PositionManager code");
        require(address(PERMIT2).code.length > 0, "CreatePool: no Permit2 code");
        require(address(POSM.poolManager()) == address(POOL_MANAGER), "CreatePool: posm poolManager mismatch");

        // Our pool must not exist yet
        p.key = poolKey();
        p.id = p.key.toId();
        (uint160 existing,,,) = POOL_MANAGER.getSlot0(p.id);
        require(existing == 0, "CreatePool: pool already initialized");
        require(!HOOK.isRegisteredPool(p.id), "CreatePool: pool already registered");

        // Starting price from the hookless reference pool, checked against Chainlink
        (p.sqrtPriceX96,,,) = POOL_MANAGER.getSlot0(referenceKey().toId());
        require(p.sqrtPriceX96 != 0, "CreatePool: reference pool uninitialized");
        p.expectedTick = TickMath.getTickAtSqrtPrice(p.sqrtPriceX96);
        p.poolUsd8 = (uint256(p.sqrtPriceX96) * uint256(p.sqrtPriceX96) * 1e20) >> 192;
        (, int256 answer,, uint256 updatedAt,) = ETH_USD_FEED.latestRoundData();
        require(answer > 0, "CreatePool: bad feed answer");
        require(block.timestamp - updatedAt <= MAX_FEED_AGE, "CreatePool: stale feed");
        p.feedUsd8 = uint256(answer);
        uint256 diff = p.poolUsd8 > p.feedUsd8 ? p.poolUsd8 - p.feedUsd8 : p.feedUsd8 - p.poolUsd8;
        require(diff * 10_000 <= p.feedUsd8 * MAX_PRICE_DEVIATION_BPS, "CreatePool: price deviates >1% from feed");

        // Full-range liquidity for ~$5 per side at the starting price
        p.tickLower = TickMath.minUsableTick(TICK_SPACING);
        p.tickUpper = TickMath.maxUsableTick(TICK_SPACING);
        _sizePosition(p);

        // Balances
        require(signer.balance >= uint256(p.amount0Max) + GAS_RESERVE, "CreatePool: ETH short");
        require(IERC20(USDC).balanceOf(signer) >= uint256(p.amount1Max) + PROOF_USDC, "CreatePool: USDC short");
    }

    function _sizePosition(Plan memory p) internal pure {
        uint160 sqrtA = TickMath.getSqrtPriceAtTick(p.tickLower);
        uint160 sqrtB = TickMath.getSqrtPriceAtTick(p.tickUpper);
        uint256 ethFor5 = USDC_PER_SIDE * 1e20 / p.poolUsd8;
        p.liquidity = LiquidityAmounts.getLiquidityForAmounts(p.sqrtPriceX96, sqrtA, sqrtB, ethFor5, USDC_PER_SIDE);
        (p.amount0, p.amount1) = LiquidityAmounts.getAmountsForLiquidity(p.sqrtPriceX96, sqrtA, sqrtB, p.liquidity);
        p.amount0Max = uint128(p.amount0 * (100 + SLACK_PCT) / 100);
        p.amount1Max = uint128(p.amount1 * (100 + SLACK_PCT) / 100);
    }

    function _execute(Plan memory p, address signer) internal returns (Result memory r) {
        r.id = p.id;
        r.sqrtPriceX96 = p.sqrtPriceX96;
        r.liquidity = p.liquidity;
        r.amount0Max = p.amount0Max;
        r.amount1Max = p.amount1Max;
        r.tokenId = POSM.nextTokenId();

        uint256 pmEthBefore = address(POOL_MANAGER).balance;
        uint256 pmUsdcBefore = IERC20(USDC).balanceOf(address(POOL_MANAGER));
        uint256 posmEthBefore = address(POSM).balance;
        uint256 posmUsdcBefore = IERC20(USDC).balanceOf(address(POSM));

        // Exact approvals only
        require(IERC20(USDC).approve(address(PERMIT2), p.amount1Max), "CreatePool: USDC approve failed");
        PERMIT2.approve(USDC, address(POSM), uint160(p.amount1Max), uint48(block.timestamp + PERMIT2_EXPIRY));

        // MINT_POSITION -> SETTLE_PAIR (ETH from msg.value, USDC via Permit2) -> SWEEP unused ETH to signer
        bytes memory actions =
            abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR), uint8(Actions.SWEEP));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            p.key, p.tickLower, p.tickUpper, uint256(p.liquidity), p.amount0Max, p.amount1Max, signer, bytes("")
        );
        params[1] = abi.encode(p.key.currency0, p.key.currency1);
        params[2] = abi.encode(p.key.currency0, signer);

        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(IPoolInitializer_v4.initializePool, (p.key, p.sqrtPriceX96));
        calls[1] = abi.encodeCall(
            IPositionManager.modifyLiquidities, (abi.encode(actions, params), block.timestamp + MINT_DEADLINE)
        );

        bytes[] memory results = POSM.multicall{value: p.amount0Max}(calls);

        // initializePool returns type(int24).max instead of reverting when initialize fails
        int24 initTick = abi.decode(results[0], (int24));
        require(initTick != type(int24).max, "CreatePool: initializePool failed (pool already initialized?)");
        require(initTick == p.expectedTick, "CreatePool: init tick mismatch");

        // Price after the multicall must be exactly the one we passed (a full-range mint doesn't move it)
        (uint160 sqrtAfter,,,) = POOL_MANAGER.getSlot0(p.id);
        require(sqrtAfter == p.sqrtPriceX96, "CreatePool: pool price differs from the one passed");

        r.ethUsed = address(POOL_MANAGER).balance - pmEthBefore;
        r.usdcUsed = IERC20(USDC).balanceOf(address(POOL_MANAGER)) - pmUsdcBefore;
        require(address(POSM).balance == posmEthBefore, "CreatePool: ETH left in PositionManager");
        require(IERC20(USDC).balanceOf(address(POSM)) == posmUsdcBefore, "CreatePool: USDC left in PositionManager");
    }

    function _verifyAfter(Plan memory p, Result memory r) internal view {
        require(HOOK.isRegisteredPool(p.id), "CreatePool: pool not registered");
        require(POOL_MANAGER.getLiquidity(p.id) == p.liquidity, "CreatePool: unexpected pool liquidity");
        require(r.ethUsed <= p.amount0Max && r.usdcUsed <= p.amount1Max, "CreatePool: used more than max");
    }

    function _logResult(Result memory r) internal pure {
        console2.log("PoolId");
        console2.logBytes32(PoolId.unwrap(r.id));
        console2.log("sqrtPriceX96 ", r.sqrtPriceX96);
        console2.log("tokenId      ", r.tokenId);
        console2.log("liquidity    ", r.liquidity);
        console2.log("ETH used wei ", r.ethUsed);
        console2.log("ETH max wei  ", r.amount0Max);
        console2.log("USDC used raw", r.usdcUsed);
        console2.log("USDC max raw ", r.amount1Max);
    }
}
