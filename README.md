# BatchDistributeHook — Uniswap V4

A Uniswap V4 hook that lets pool operators **push** tokens to up to 200 recipients in a single transaction by routing transfers through [Spraay](https://spraay.app)'s on-chain batch contract.

Port of the [PancakeSwap Infinity `BatchDistributeHook`](https://github.com/pancakeswap/infinity-hooks/pull/31) to V4's hook architecture. TypeScript SDK: [`@spraay/dex-adapters/uniswap-v4`](https://github.com/plagtech/spraay-dex-adapters).

## Push vs. pull distribution

Uniswap V4's native incentive flows are **pull-based**: LP fees accrue to positions and `donate()` credits in-range liquidity, and each LP has to collect. That works well for open, continuous incentives, but it is awkward for smaller, targeted programs:

- Every recipient pays gas to claim, so small rewards often go unclaimed.
- Recipients who are not LPs (contributors, market makers, community members, partner treasuries) cannot be paid through the pool at all.
- Every program needs a claim UI and someone to tell recipients to use it.

`BatchDistributeHook` adds a **push** model next to these flows. The pool operator works out the recipient list off-chain (for example from a liquidity snapshot, volume, or a contributor list) and delivers everything in one call. Recipients do nothing and pay no gas. Each distribution is tied on-chain to the V4 pool it belongs to.

|                     | Pull (LP fees / `donate`)     | Push (`BatchDistributeHook`)               |
| ------------------- | ----------------------------- | ------------------------------------------ |
| Who pays gas        | Each recipient, on collect    | The operator, once per batch               |
| Eligible recipients | Positions in the pool         | Any address                                |
| Allocation logic    | On-chain (pro-rata, in range) | Off-chain, decided by the operator         |
| Recipient action    | Collect                       | None                                       |
| Best for            | Open, continuous incentives   | Targeted payouts, airdrops, revenue shares |

## How it works

```
operator ──batchDistribute(poolId, token, recipients, amounts)──▶ BatchDistributeHook
                                                                    │ 1. check operator, pool, ≤200 recipients
                                                                    │ 2. quote amount + Spraay fee
                                                                    │ 3. pull exactly that from operator
                                                                    │ 4. approve Spraay for exactly that
                                                                    ▼
                                                   Spraay.sprayToken / sprayETH / sprayEqual
                                                                    │
                                              ┌──────────┬──────────┼──────────┬──────────┐
                                              ▼          ▼          ▼          ▼          ▼
                                          recipient₁ recipient₂    ...    recipient₂₀₀  fee recipient
```

- **Holds no funds between calls, with one exception.** Each call pulls exactly `amount + fee` from the operator and approves Spraay for exactly that amount. Undelivered amounts and excess native currency are refunded in the same transaction. The exception is an undelivered native refund the operator can't receive, for any reason, including a temporary one such as a paused `receive()`. The batch still succeeds, the hook emits `NativeRefundHeld`, and the amount is recorded in `pendingRefunds` for the operator to withdraw with `claimRefund(to)`. Excess `msg.value` the operator can't receive reverts the call instead.
- **Pool-attributed.** `afterInitialize` registers every pool created with this hook, and distributions must reference a registered `PoolId`. `afterDonate` emits `PoolDonation`, so indexers can see pull-side and push-side incentives for the same pool.
- **No effect on swaps or liquidity.** Only `afterInitialize` and `afterDonate` are enabled and neither returns a delta, so swaps and liquidity changes cost no extra gas. Distributions never touch PoolManager accounting.

### Hook permissions

V4 reads hook permissions from the low 14 bits of the hook's **address**, so the hook must be deployed to an address with exactly these bits set (`0x…1010`). The deploy script mines a CREATE2 salt with `HookMiner`.

| Callback          | Flag      | Enabled | Purpose                             |
| ----------------- | --------- | ------- | ----------------------------------- |
| `afterInitialize` | `1 << 12` | ✅      | Register the pool for distributions |
| `afterDonate`     | `1 << 4`  | ✅      | Emit `PoolDonation` for indexing    |
| everything else   |           | ❌      |                                     |

## Interface

```solidity
// token == address(0) distributes the native currency (ETH / BNB)
function batchDistribute(PoolId poolId, address token, address[] calldata recipients, uint256[] calldata amounts)
    external payable;                                   // → Spraay.sprayToken / sprayETH

function batchDistributeEqual(PoolId poolId, address token, address[] calldata recipients, uint256 amountEach)
    external payable;                                   // → Spraay.sprayEqual

function quoteTotalCost(uint256 totalAmount) external view returns (uint256); // amount + Spraay fee

function pendingRefunds(address operator) external view returns (uint256);    // held native refund
function claimRefund(address to) external;                                    // withdraw the caller's held refund

// owner only
function setSpraayContract(address newSpraay) external;
function setOperator(address operator, bool allowed) external;
function rescueTokens(address token, address to, uint256 amount) external; // token == address(0) rescues native currency, never held refunds
function releaseRefund(address operator) external;                         // pays a held refund to that operator only
```

**Roles:**

- **Owner** (`Ownable2Step`) manages operators, can point the hook at a new Spraay deployment, and can recover stray ERC-20s or force-sent native currency, but can't take held refunds. Ownership can be transferred but not renounced. The owner is not automatically an operator. The owner is a constructor argument because the CREATE2 deployer, not the caller, is `msg.sender` at deploy time.
- **Operators** trigger distributions and fund them. A contract operator must be able to receive native currency or call `claimRefund`, or held funds are lost to it for good. The distribution functions return nothing, so a contract that needs to detect a hold on-chain must compare `pendingRefunds` before and after the call. Off-chain, watch for `NativeRefundHeld`.

**Funding a distribution:**

- **ERC-20:** `approve(hook, quoteTotalCost(sum(amounts)))`, then call `batchDistribute`.
- **Native:** send `msg.value >= quoteTotalCost(sum(amounts))`. The hook refunds any excess, and the call reverts if the operator can't receive it.

## Spraay fee

Spraay charges `feeBps` (currently **30 bps = 0.3%**) **on top of** the distributed amount. Recipients receive exactly the amounts specified, and the operator pays `total + total * feeBps / 10_000`. The hook reads the fee from Spraay at call time through `calculateTotalCost`, so a fee change on Spraay's side needs no change to the hook. Spraay caps `feeBps` at 500.

## Gas

Execution gas for one ERC-20 distribution to fresh addresses, from `test/BatchDistributeHook.gas.t.sol` (includes the 21k transaction base cost, excludes calldata):

| Recipients | Hook (1 tx) | Minimal loop contract (1 tx) | N separate transfers | Hook vs. N transfers |
| ---------: | ----------: | ---------------------------: | -------------------: | -------------------: |
|          5 |     319,691 |                      185,812 |              361,340 |                 −12% |
|         50 |   1,598,859 |                    1,380,385 |            3,614,000 |                 −56% |
|        100 |   3,020,783 |                    2,707,667 |            7,228,000 |                 −58% |
|        200 |   5,866,889 |                    5,362,392 |           14,456,000 |                 −59% |

Against one transfer per recipient, the hook saves more than half the gas from about 50 recipients up. A purpose-built loop contract without fee, pool attribution or access control is about 8–15% cheaper per batch; the hook trades that for same-transaction funding, operator roles, native-currency support with refunds, and on-chain attribution to a V4 pool. These numbers are measured against `MockSpraay`, which is the earlier Spraay source, not the contract now deployed on Base. Reproduce with `forge test --match-contract BatchDistributeHookGasTest -vv`.

## Deployments

### BatchDistributeHook

| Chain        | Hook                                         | Deploy tx                                                                                                                         | Basescan                                                                                     |
| ------------ | -------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------- |
| Base (8453)  | `0x2aB86A34661C0629C62A0f1980c96D41Ea471010` | [`0x3caf0284…0f61c`](https://basescan.org/tx/0x3caf0284bd79807803b5999672c62bf762be66b2b9d1378a873ae5c15190f61c) | [verified source](https://basescan.org/address/0x2aB86A34661C0629C62A0f1980c96D41Ea471010#code) |

Full deploy tx hash: `0x3caf0284bd79807803b5999672c62bf762be66b2b9d1378a873ae5c15190f61c` (block 54190974). Constructor arguments and salt are recorded in [`deployments/base.json`](deployments/base.json).

The earlier hook at `0xB9c1aB7BD023C784c19B8e9F10CE9CDEd9fF9010` is superseded and should not be used for new pools.

### Dependencies

| Chain     | Spraay (`SprayContract`)                     | V4 PoolManager                               |
| --------- | -------------------------------------------- | -------------------------------------------- |
| Base      | `0x4B1d57EBFaBDF3F21F30f210a1d95f649E9edD4c` | `0x498581fF718922c3f8e6A244956aF099B2652b2b` |
| BNB Chain | `0x3093a2951FB77b3beDfB8BA20De645F7413432C1` | `0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF` |

The Base contract is built from `src/SprayContract.sol` and skips failed recipients. It is verified on Basescan and Sourcify. The BNB Chain contract is the earlier version, which reverts the whole batch when a recipient fails, and is verified on Sourcify. The addresses are also available in Solidity via `src/SpraayAddresses.sol`. Other V4 chains are supported as soon as Spraay is deployed there.

```sh
# set DEPLOYER_PRIVATE_KEY, HOOK_OWNER, HOOK_OPERATOR in .env (see .env.example)
forge script script/DeployBatchDistributeHook.s.sol:DeployBatchDistributeHookScript \
    --rpc-url base --broadcast
```

The script mines a salt for the `afterInitialize | afterDonate` flags, deploys through the deterministic CREATE2 deployer (`0x4e59b44847b379578588920cA78FbF26c0B4956C`), checks the resulting address, and prints the matching `forge verify-contract` command.

## Live pool on Base

A native ETH / USDC pool uses the hook on Base. Creating it registered the PoolId with the hook, so distributions can be attributed to it.

| | |
| --- | --- |
| PoolId | `0x1e2f50bab1ef6f8b8b59cebf2d787d46ab8f9a29a8be78450c0214a608b2bc79` |
| Pool key | `currency0` `0x0000000000000000000000000000000000000000` (native ETH), `currency1` `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913` (USDC), `fee` 3000, `tickSpacing` 60, `hooks` `0x2aB86A34661C0629C62A0f1980c96D41Ea471010` |
| Pool creation | [`0x64579b5e…319883`](https://basescan.org/tx/0x64579b5eb6a857150a4e498931d106e19be38c7d4deab8f654b09fb5da319883) (block 63702699) |
| Distribution proof | [`0xf040b24f…7d16ef9a`](https://basescan.org/tx/0xf040b24f660e041a0a3ce66ecb386f90f71982ed75c51af07ff356097d16ef9a): `batchDistributeEqual` of 1000 raw USDC to each of 3 recipients, plus the 0.3% fee, in one transaction |

The liquidity is a small test position (about $5 of ETH and $5 of USDC, full range), not a trading venue. The pool creation and the full proof records are in [`deployments/base.json`](deployments/base.json).

Distributions on this deployment are operator-only. An operator points a distribution at the pool by passing its PoolId as `poolId` to `batchDistribute` or `batchDistributeEqual`. Teams that want operator access can [open an issue](https://github.com/plagtech/spraay-uniswap-v4-hook/issues) on this repo. A self-serve version, where a pool's creator operates their own pool, is planned.

**Gas limit.** Spraay only attempts each transfer while at least 150,000 gas remains (`MIN_GAS_PER_TRANSFER`, `src/SprayContract.sol:271` and `:281`). Callers must leave at least 150k gas beyond what the call uses, or the batch reverts with `Insufficient gas`. Use `eth_estimateGas`, which finds a limit that passes the check. A limit set by simulating the call and multiplying its gas used, which is what `forge script` does by default, can revert. Example: [`0x357b3025…40655c50`](https://basescan.org/tx/0x357b3025df00c25621d5408a276abe0092459c906d4775a8e72fc84a40655c50) reverted with a 295,868 limit for a three-recipient batch that uses 214,204 gas. `eth_estimateGas` gave 376,714, and the same call succeeded with a 450,000 limit.

The [Gas](#gas) table above was measured against `MockSpraay`, not the deployed contract, so it doesn't reflect this check.

## Development

```sh
git clone --recursive https://github.com/plagtech/spraay-uniswap-v4-hook
forge build
forge test

# against the live Spraay + V4 PoolManager deployments
BASE_RPC_URL=https://mainnet.base.org BSC_RPC_URL=https://bsc-dataseed.binance.org \
    forge test --match-contract BatchDistributeHookForkTest
```

Built on [OpenZeppelin uniswap-hooks](https://github.com/OpenZeppelin/uniswap-hooks) (`BaseHook`) and [hookmate](https://github.com/akshatmittal/hookmate), matching [Uniswap/v4-template](https://github.com/Uniswap/v4-template). Unit tests place the hook at a flag-encoded address with `deployCodeTo` and run against a local PoolManager, including a real add-liquidity → `donate` → `settle` round trip. `test/mocks/MockSpraay.sol` is a copy of the earlier verified Spraay source in which only the import paths and the contract name are changed.

## Limitations

- Fee-on-transfer and rebasing tokens are not supported, because Spraay pulls the exact gross amount.
- Each call is limited to 200 recipients (Spraay's `MAX_RECIPIENTS`). Larger lists must be split across several calls.
- On Base, failed recipients are skipped and their amounts refunded, so a successful transaction doesn't mean everyone was paid. The batch reverts only if every recipient fails.
- On BNB Chain, Spraay is still the earlier contract, so a recipient that fails makes the whole batch revert. The hook isn't deployed there yet.
- Allocation is trusted to the operator. The hook enforces who can distribute, not who should receive.

## Related

- PancakeSwap Infinity: [pancakeswap/infinity-hooks#31](https://github.com/pancakeswap/infinity-hooks/pull/31)
- SushiSwap: [sushi-labs/sushiswap#2324](https://github.com/sushi-labs/sushiswap/pull/2324)
- Balancer v3: [balancer/scaffold-balancer-v3#138](https://github.com/balancer/scaffold-balancer-v3/pull/138)

## License

MIT
