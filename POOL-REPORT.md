# Pool report: first Uniswap v4 pool on BatchDistributeHook (Base mainnet)

Date: 2026-11-28. Brief: `CLAUDE-CODE-BRIEF-v4-hook-pool.md`. Signer, hook owner and operator: `0x867c6c5487Ea8504010B776a7a1475751F1b40a1`.

## Result

| | |
| --- | --- |
| PoolId | `0x1e2f50bab1ef6f8b8b59cebf2d787d46ab8f9a29a8be78450c0214a608b2bc79` |
| Pool key | (`0x0000000000000000000000000000000000000000`, `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913`, 3000, 60, `0x2aB86A34661C0629C62A0f1980c96D41Ea471010`) |
| Starting sqrtPriceX96 | `3211576634845104458276440` (tick −202277) |
| Position | tokenId 3260232, owner signer, ticks −887220 to 887220, liquidity 123347768903 |
| Liquidity added | 0.003042934418686274 ETH + 5.000000 USDC (about $10, a small test position) |
| Proof | `batchDistributeEqual` of 1000 raw USDC to 3 recipients succeeded in one transaction |
| Donate proof | skipped: no deployed periphery path for an EOA donate |

## Transactions

| # | Phase | Purpose | Tx hash | Block | Status | Gas used | Fee (wei) |
| -: | --- | --- | --- | -: | --- | -: | -: |
| 1 | 2 | USDC `approve(Permit2, 5099998)` | `0xfc32629d8de5a6612910e6c1f1f23198ed5c0f257096dffaa41e60454cc8fa25` | 63702686 | success | 55,377 | 333,059,598,060 |
| 2 | 2 | Permit2 `approve(USDC, PositionManager, 5099998, +30 min)` | `0xf9cf7ad236ce5b3a12b4e9d6b16041cab78c2c177205eff707275d1ea8eeb51b` | 63702688 | success | 47,590 | 286,441,312,926 |
| 3 | 2 | PositionManager `multicall`: `initializePool` + mint | `0x64579b5eb6a857150a4e498931d106e19be38c7d4deab8f654b09fb5da319883` | 63702699 | success | 462,721 | 2,778,895,289,871 |
| 4 | 3 | USDC `approve(Permit2, 0)`: clear 99,998 leftover slack | `0xd329ca014d7d20fe0011b835309d9c4c32277c9282db360291c52e4c5f417da6` | 63704108 | success | 33,441 | 201,507,228,849 |
| 5 | 3 | USDC `approve(hook, 3009)` | `0x662895465c69278249869faf9d2e874812d9f95a694b75c7c2d668f6aa9342e4` | 63704281 | success | 55,425 | 344,188,182,983 |
| 6 | 3 | `batchDistributeEqual`, first attempt | `0x357b3025df00c25621d5408a276abe0092459c906d4775a8e72fc84a40655c50` | 63704292 | **failed** | 164,246 | 1,018,962,230,171 |
| 7 | 3 | `batchDistributeEqual`, retry with 450,000 gas limit | `0xf040b24f660e041a0a3ce66ecb386f90f71982ed75c51af07ff356097d16ef9a` | 63705681 | success | 214,204 | 1,259,306,985,782 |

Fees include Base's L1 data fee. Every figure was read from the mainnet receipts.

## Total spend

| Item | Amount |
| --- | --- |
| Gas, all 7 transactions | 6,222,360,828,642 wei = 0.000006222 ETH (about $0.010 at $1,643.84) |
| Proof USDC (3000 distributed + 9 fee) | 0.003009 USDC |
| **Spend outside the liquidity** | **about $0.013, against the $1 cap** |
| Liquidity (stays in the position) | 0.003042934418686274 ETH + 5.000000 USDC |

Cross-check: the signer's ETH went from 5,435,620,996,700,093 wei (block 63702575) to 2,386,464,217,185,177 wei. The difference of 3,049,156,779,514,916 wei is exactly the liquidity ETH plus the seven fees. Nonces moved from 40 to 47, with no other transactions in between.

## Gate 0: recon and preflight

- Repo on `main` at `5b333d3`. The only uncommitted files were five untracked ones, left untouched. `forge build` was clean and all 113 tests passed.
- `DEPLOYER_PRIVATE_KEY` derives to `0x867c…40a1`. The hook reports `isOperator(signer)` true, `owner()` equal to the signer, and `spraay()` equal to `0x4B1d…dD4c`.
- PositionManager `0x7C5f…9bDc` (23,877 bytes) and Permit2 (9,152 bytes) have code. `posm.poolManager()` is `0x4985…2b2b`.
- Our pool was uninitialized (`sqrtPriceX96 == 0`, liquidity 0) and `isRegisteredPool` was false.
- The hookless reference pool `0xe070…7eb9` was at sqrtPriceX96 `3211576634845104458276440`, or $1,643.15. Chainlink ETH/USD read $1,646.56, 0.21% apart and inside the 1% limit.
- The signer held 0.005436 ETH and 5.905668 USDC, enough that no swap was needed.
- Call encoding, from pinned v4-periphery 1.0.3:
  - `multicall([initializePool(key, sqrtPriceX96), modifyLiquidities(abi.encode(actions, params), deadline)])`
  - Actions `MINT_POSITION`, `SETTLE_PAIR`, `SWEEP(ETH, signer)`.
  - ETH settles from `msg.value` and unused ETH is swept back to the signer. USDC settles through `permit2.transferFrom`.
- Findings:
  - `initializePool` returns `type(int24).max` instead of reverting when initialization fails (`PoolInitializer_v4.sol:14-17`).
  - `Actions.DONATE` is "not supported in the position manager or router" (`Actions.sol:23-25`), so the donate proof is skipped.

## Gate 1: build and fork proof

- `script/CreatePool.s.sol` re-runs every Gate 0 check on-chain. It also requires the Chainlink feed to be under 1 hour old, a check LP chose to keep.
- Approvals are exact, and the mint has a 10-minute deadline.
- After the multicall, the script reverts if `initializePool` returned `type(int24).max`, if the init tick differs from the expected one, or if slot0's `sqrtPriceX96` isn't the one passed. These checks were added at LP's request.
- `test/CreatePool.fork.t.sol` has 7 fork tests: registration and mint, the distribution proof, an unregistered pool still reverting, a second run reverting, and front-runs at the same price, 0.5% off and 5% off.
- A mutation check showed the return-value check is the only guard against a front-run at the same price. The slot0 readback catches a front-run near our price.
- The full suite passed 120 of 120. The fork test ran at the latest block during Phase 1. In Phase 4 it was pinned to block 63702698, the block before the real pool creation, because the script correctly refuses to run once the pool exists.
- Simulated gas was 823,450 (about 0.000009 ETH).

## Gate 2: mainnet pool creation

- The re-simulation just before broadcast gave the identical sqrtPriceX96, so the price moved 0%. Chainlink was at $1,643.84, 0.04% apart.
- Broadcast once as transactions 1–3, all successful.
- The multicall receipt contains PoolManager `Initialize` and `ModifyLiquidity` for our PoolId, the hook's `PoolRegistered(0x1e2f…bc79)`, and the PositionManager NFT `Transfer` from `0x0` to the signer for tokenId 3260232.
- Mainnet state at block 63703111:
  - `isRegisteredPool` true.
  - Pool liquidity 123347768903.
  - slot0 sqrtPriceX96 `3211576634845104458276440`, tick −202277, LP fee 3000, protocol fee 0.
  - `ownerOf(3260232)` is the signer, and position liquidity is 123347768903.
  - PositionManager holds 0 USDC.
- Spend from receipts and per-block balances was 0.003042934418686274 ETH and 5,000,000 raw USDC, matching the simulation to the wei.
- 99,998 raw USDC of allowance was left (the 2% slack): USDC to Permit2 with no expiry, and Permit2 to PositionManager expiring at 1795932699.

## Gate 3: mainnet proofs

- Transaction 4 zeroed the USDC → Permit2 allowance, which then read 0 on mainnet.
- Transaction 5 approved the hook for exactly `quoteTotalCost(3000)` = 3009.
- **First attempt failed** (transaction 6):
  - SprayContract reverted with `Insufficient gas` at `require(gasleft() >= MIN_GAS_PER_TRANSFER)` (`src/SprayContract.sol:281`, 150,000 before each transfer).
  - Forge's default limit of about 1.3× gas used (295,868) covers what the call consumes, but not that headroom.
  - `eth_estimateGas` returned 376,714. Everything rolled back, and the 3009 approval was left unused.
- **Retry** (transaction 7), on LP's go:
  - It reused the existing 3009 approval, with no new approve.
  - It ran with an explicit gas limit of 450,000, set in `script/PoolProof.s.sol` with a comment citing the check.
  - It succeeded, using 214,204 gas.
- Receipt:
  - `BatchDistributed(poolId 0x1e2f…bc79, operator 0x867c…40a1, USDC, 3, 3000, 9)`.
  - USDC moved signer → hook 3009, then hook → SprayContract 3009, then 1000 to each recipient and 9 to the fee recipient.
  - No `BatchRefunded` and no `NativeRefundHeld`.
- Mainnet state at block 63705783:
  - Each recipient holds exactly 1000 raw USDC: `0x8abF7609a1a31A90916D33E4D4D1874F9a4eb839`, `0xe69fc2AcE44ca425Aa7a12cD26Fdc1B4742F539d`, `0x2f92fF3B5a5Cc6343F82B79d3773C2378EB6aD6d`. They are derived as `keccak256(abi.encodePacked("batchdistribute.pool.proof.recipient.", i))` for i = 1..3.
  - The fee recipient `0x033d…71b5` went from 139,420 to 139,429.
  - The hook and SprayContract each hold 0 USDC, so the hook's balance is unchanged.
  - The signer's allowances to the hook and to Permit2 are both 0, and the hook's allowance to SprayContract is 0.
- Donate proof: skipped, because there is no deployed periphery path for an EOA donate.
- No swap proof in this session, per the brief.

## Open items

- The Permit2 → PositionManager allowance of 99,998 expires at 1795932699, 30 minutes after the mint. Until then it can't move funds, because the USDC → Permit2 allowance behind it is 0. It needs no action.
- Any operator using a simulate-and-multiply gas limit will hit the same `Insufficient gas` revert. The README now documents this.
