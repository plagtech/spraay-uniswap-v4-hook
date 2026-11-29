// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

import {BatchDistributeHook} from "../src/BatchDistributeHook.sol";

/**
 * Phase 3 mainnet proofs against the live ETH/USDC pool on BatchDistributeHook (Base).
 *
 * Zero the leftover USDC -> Permit2 allowance from CreatePool:
 *   forge script script/PoolProof.s.sol:PoolProofScript --sig "zeroPermit2Allowance()" --rpc-url base --broadcast
 *
 * batchDistributeEqual: 1000 raw USDC to each of 3 keyless recipients, exact approval of quoteTotalCost(3000):
 *   forge script script/PoolProof.s.sol:PoolProofScript --rpc-url base --broadcast
 */
contract PoolProofScript is Script {
    uint256 internal constant BASE_CHAIN_ID = 8453;
    address internal constant SIGNER = 0x867c6c5487Ea8504010B776a7a1475751F1b40a1;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    BatchDistributeHook internal constant HOOK = BatchDistributeHook(payable(0x2aB86A34661C0629C62A0f1980c96D41Ea471010));
    PoolId internal constant POOL_ID = PoolId.wrap(0x1e2f50bab1ef6f8b8b59cebf2d787d46ab8f9a29a8be78450c0214a608b2bc79);

    uint256 internal constant AMOUNT_EACH = 1000;
    uint256 internal constant RECIPIENT_COUNT = 3;
    uint256 internal constant EXPECTED_COST = 3009; // 3000 + 0.3% Spraay fee
    uint256 internal constant DISTRIBUTE_GAS_LIMIT = 450_000;

    function recipient(uint256 index) public pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked("batchdistribute.pool.proof.recipient.", index)))));
    }

    function _key() internal view returns (uint256 key) {
        require(block.chainid == BASE_CHAIN_ID, "PoolProof: not Base");
        key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        require(vm.addr(key) == SIGNER, "PoolProof: unexpected signer");
    }

    function zeroPermit2Allowance() external {
        uint256 key = _key();
        console2.log("USDC allowance to Permit2 before", IERC20(USDC).allowance(SIGNER, PERMIT2));

        vm.startBroadcast(key);
        require(IERC20(USDC).approve(PERMIT2, 0), "PoolProof: approve failed");
        vm.stopBroadcast();

        require(IERC20(USDC).allowance(SIGNER, PERMIT2) == 0, "PoolProof: allowance not zero");
        console2.log("USDC allowance to Permit2 after", IERC20(USDC).allowance(SIGNER, PERMIT2));
    }

    function run() external {
        uint256 key = _key();
        require(HOOK.isOperator(SIGNER), "PoolProof: signer not operator");
        require(HOOK.isRegisteredPool(POOL_ID), "PoolProof: pool not registered");

        address[] memory recipients = new address[](RECIPIENT_COUNT);
        for (uint256 i; i < RECIPIENT_COUNT; ++i) {
            recipients[i] = recipient(i + 1);
            require(recipients[i].code.length == 0, "PoolProof: recipient has code");
            require(IERC20(USDC).balanceOf(recipients[i]) == 0, "PoolProof: recipient already funded");
            console2.log("recipient", recipients[i]);
        }

        uint256 cost = HOOK.quoteTotalCost(AMOUNT_EACH * RECIPIENT_COUNT);
        require(cost == EXPECTED_COST, "PoolProof: unexpected cost");
        require(IERC20(USDC).balanceOf(SIGNER) >= cost, "PoolProof: USDC short");
        uint256 hookBefore = IERC20(USDC).balanceOf(address(HOOK));

        // Reuse an exact approval left by an earlier attempt; otherwise approve exactly `cost`
        uint256 allowance = IERC20(USDC).allowance(SIGNER, address(HOOK));
        require(allowance == 0 || allowance == cost, "PoolProof: unexpected hook allowance");

        vm.startBroadcast(key);
        if (allowance == 0) require(IERC20(USDC).approve(address(HOOK), cost), "PoolProof: approve failed");
        // Explicit gas limit: SprayContract.sol:281 requires 150k gas to remain before *each* transfer
        // (MIN_GAS_PER_TRANSFER). Forge's default limit (~1.3x gas used, 295,868) reverted with
        // "Insufficient gas" in tx 0x357b3025...40655c50; eth_estimateGas gives 376,714.
        HOOK.batchDistributeEqual{gas: DISTRIBUTE_GAS_LIMIT}(POOL_ID, USDC, recipients, AMOUNT_EACH);
        vm.stopBroadcast();

        for (uint256 i; i < RECIPIENT_COUNT; ++i) {
            require(IERC20(USDC).balanceOf(recipients[i]) == AMOUNT_EACH, "PoolProof: recipient amount");
        }
        require(IERC20(USDC).balanceOf(address(HOOK)) == hookBefore, "PoolProof: hook balance changed");
        require(IERC20(USDC).allowance(SIGNER, address(HOOK)) == 0, "PoolProof: leftover hook allowance");
        console2.log("cost", cost);
    }
}
