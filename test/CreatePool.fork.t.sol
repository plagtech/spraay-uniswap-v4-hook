// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";

import {BatchDistributeHook} from "../src/BatchDistributeHook.sol";
import {SprayContract} from "../src/SprayContract.sol";
import {CreatePoolScript} from "../script/CreatePool.s.sol";

interface IERC721Owner {
    function ownerOf(uint256 tokenId) external view returns (address);
}

/// @dev Exposes the script's execute step with a plan built earlier, to simulate a front-run
contract CreatePoolHarness is CreatePoolScript {
    function executeAs(Plan memory plan, address signer) external returns (Result memory r) {
        vm.startBroadcast(signer);
        r = _execute(plan, signer);
        vm.stopBroadcast();
    }
}

/// @notice Runs CreatePoolScript against a Base fork pinned just before the real pool creation, then proves the hook's
/// pool-gated distribution works against the new pool. Skipped unless BASE_RPC_URL is set.
contract CreatePoolForkTest is Test {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    IPoolManager constant POOL_MANAGER = IPoolManager(0x498581fF718922c3f8e6A244956aF099B2652b2b);
    address constant POSM = 0x7C5f5A4bBd8fD63184577525326123B519429bDc;
    IAllowanceTransfer constant PERMIT2 = IAllowanceTransfer(0x000000000022D473030F116dDEE9F6B43aC78BA3);
    BatchDistributeHook constant HOOK = BatchDistributeHook(payable(0x2aB86A34661C0629C62A0f1980c96D41Ea471010));
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant SIGNER = 0x867c6c5487Ea8504010B776a7a1475751F1b40a1;
    uint256 constant FORK_BLOCK = 63_702_698;

    event PoolRegistered(PoolId indexed poolId);

    CreatePoolScript script;
    CreatePoolScript.Result result;

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        // Pinned to the block before the real pool creation (tx 0x64579b5e…319883 in block 63702699),
        // since on later blocks the pool exists and the script correctly refuses to run
        vm.createSelectFork(rpc, FORK_BLOCK);
        assertEq(block.chainid, 8453);

        // Fund the signer with deal so the test doesn't depend on its live balances
        vm.deal(SIGNER, 0.01 ether);
        deal(USDC, SIGNER, 10e6);

        script = new CreatePoolScript();
    }

    function _create() internal {
        PoolId id = script.poolKey().toId();
        uint256 posmEthBefore = POSM.balance;
        uint256 posmUsdcBefore = IERC20(USDC).balanceOf(POSM);
        uint256 signerEthBefore = SIGNER.balance;
        uint256 signerUsdcBefore = IERC20(USDC).balanceOf(SIGNER);

        vm.expectEmit(true, false, false, false, address(HOOK));
        emit PoolRegistered(id);
        result = script.runAs(SIGNER);

        assertEq(PoolId.unwrap(result.id), PoolId.unwrap(id));
        // No ETH or USDC left in PositionManager; unused ETH came back to the signer
        assertEq(POSM.balance, posmEthBefore, "ETH left in posm");
        assertEq(IERC20(USDC).balanceOf(POSM), posmUsdcBefore, "USDC left in posm");
        assertEq(signerEthBefore - SIGNER.balance, result.ethUsed, "signer ETH spend != used");
        assertEq(signerUsdcBefore - IERC20(USDC).balanceOf(SIGNER), result.usdcUsed, "signer USDC spend != used");
    }

    function test_Fork_CreatePool_RegistersAndMints() public {
        _create();

        assertTrue(HOOK.isRegisteredPool(result.id), "not registered");
        assertEq(IERC721Owner(POSM).ownerOf(result.tokenId), SIGNER, "position owner");
        assertGt(POOL_MANAGER.getLiquidity(result.id), 0, "no liquidity");
        (uint160 sqrtPriceX96,,,) = POOL_MANAGER.getSlot0(result.id);
        assertEq(sqrtPriceX96, result.sqrtPriceX96, "price");

        assertGt(result.ethUsed, 0);
        assertGt(result.usdcUsed, 0);
        assertLe(result.ethUsed, result.amount0Max);
        assertLe(result.usdcUsed, result.amount1Max);

        // Leftover approvals are at most the unused slack
        uint256 slack = result.amount1Max - result.usdcUsed;
        (uint160 p2Amount,,) = PERMIT2.allowance(SIGNER, USDC, POSM);
        assertLe(p2Amount, slack, "permit2 allowance > slack");
        assertLe(IERC20(USDC).allowance(SIGNER, address(PERMIT2)), slack, "erc20 allowance > slack");
    }

    function test_Fork_CreatePool_RevertsIfRunTwice() public {
        _create();
        vm.expectRevert(bytes("CreatePool: pool already initialized"));
        script.buildPlan(SIGNER);
    }

    function test_Fork_CreatePool_BatchDistributeEqual() public {
        _create();

        address[] memory recipients = new address[](3);
        for (uint256 i; i < 3; ++i) {
            recipients[i] = makeAddr(string.concat("batchdistribute.pool.proof.recipient.", vm.toString(i)));
        }
        uint256 cost = HOOK.quoteTotalCost(3000);
        address feeRecipient = SprayContract(payable(address(HOOK.spraay()))).feeRecipient();
        uint256 feeBefore = IERC20(USDC).balanceOf(feeRecipient);
        uint256 hookBefore = IERC20(USDC).balanceOf(address(HOOK));
        uint256 signerBefore = IERC20(USDC).balanceOf(SIGNER);

        vm.startPrank(SIGNER);
        IERC20(USDC).approve(address(HOOK), cost);
        HOOK.batchDistributeEqual(result.id, USDC, recipients, 1000);
        vm.stopPrank();

        for (uint256 i; i < 3; ++i) {
            assertEq(IERC20(USDC).balanceOf(recipients[i]), 1000, "recipient amount");
        }
        assertEq(IERC20(USDC).balanceOf(feeRecipient) - feeBefore, cost - 3000, "fee");
        assertEq(IERC20(USDC).balanceOf(address(HOOK)), hookBefore, "hook balance changed");
        assertEq(signerBefore - IERC20(USDC).balanceOf(SIGNER), cost, "operator cost");
        assertEq(IERC20(USDC).allowance(SIGNER, address(HOOK)), 0, "leftover hook allowance");
    }

    /// Someone initializes our key at another price between the plan and the multicall.
    /// initializePool swallows the failure, so the script must catch it and revert.
    /// Within the 2% caps the mint itself would succeed, so only the script's check stops it.
    function test_Fork_CreatePool_RevertsIfFrontRunNearPrice() public {
        _frontRunThenExpect(10_025, 10_000, bytes("CreatePool: initializePool failed (pool already initialized?)"));
    }

    /// Same price as ours: everything else would succeed, only the return-value check stops it.
    function test_Fork_CreatePool_RevertsIfFrontRunSamePrice() public {
        _frontRunThenExpect(1, 1, bytes("CreatePool: initializePool failed (pool already initialized?)"));
    }

    /// Far off: the 2% amount caps in MINT_POSITION already revert before the script's check.
    function test_Fork_CreatePool_RevertsIfFrontRunFarPrice() public {
        _frontRunThenExpect(105, 100, bytes(""));
    }

    function _frontRunThenExpect(uint256 num, uint256 den, bytes memory err) internal {
        CreatePoolHarness harness = new CreatePoolHarness();
        CreatePoolScript.Plan memory plan = harness.buildPlan(SIGNER);
        POOL_MANAGER.initialize(plan.key, uint160(uint256(plan.sqrtPriceX96) * num / den));

        if (err.length == 0) vm.expectRevert();
        else vm.expectRevert(err);
        harness.executeAs(plan, SIGNER);
    }

    function test_Fork_CreatePool_UnregisteredPoolStillReverts() public {
        _create();

        address[] memory recipients = new address[](1);
        recipients[0] = makeAddr("r");
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 1000;
        PoolId randomId = PoolId.wrap(keccak256("not a pool"));

        vm.prank(SIGNER);
        vm.expectRevert(BatchDistributeHook.PoolNotRegistered.selector);
        HOOK.batchDistribute(randomId, USDC, recipients, amounts);
    }
}
