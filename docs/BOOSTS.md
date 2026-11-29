# Character capacity and Discord boosts

The existing `private.boost_confirmations` ledger remains the source of confirmed counts. The latest absolute confirmation grants one slot per confirmed active boost on top of five base slots. There is no extra business cap. The input uses PostgreSQL's nonnegative integer domain, and capacity is computed with bigint arithmetic. Every non-archived sheet uses one slot, including suspended sheets.

The staff management RPC requires a live session, an admitted linked account and the `boosts.manage` capability. No grants are created by the migration. Search accepts an exact player UUID or a Discord snowflake prefix (three decimal digits minimum), returns only admitted linked players and has a 25-row UUID cursor. Details and history use the same admission boundary. Read-only recette allows reading and blocks confirmation. Closed recette denies both.

`/api/v1/staff/boosts` searches. `GET /api/v1/staff/boosts/{playerId}` returns the observation, capacity and latest 25 history rows, with optional `before` revision. `POST` on the same player path accepts `revision`, `confirmed` and a nonblank `reason`. It appends a row when the count changes. History projects the previous count from the preceding immutable row, including when that row falls outside the current history page. The staff role has no update or delete permission on the ledger.

Reads and confirmations take `private.lock_character_capacity(player_id)`. The writer checks the expected revision after taking the lock and returns a conflict for a stale revision. Character creation and reopening already take this same lock and reject a request that requires a free slot. Lowering the count neither selects a sheet nor changes its status, and an unchanged count adds no ledger row.

## Independent observation

`boost_management.candidates` and `boost_management.observe` are private RPCs for the independently provisioned `hu_boost_consumer` role. They run in staff recette for admitted linked players, independently of role-sync pilot enrollment. Identity and admission are checked again on write. Incomplete or failed observations leave the prior record intact, observations only move forward by timestamp, and the UI labels results older than 30 minutes as stale. The observer can neither read nor confirm capacity, grant capabilities, or touch notifications or role synchronization.

Discord's Guild Member object exposes optional nullable `premium_since`. A timestamp indicates boost status, explicit null records no observed boost, a Discord Unknown Member response records absence, and an omitted field or transport failure is unavailable evidence. Neither the guild's aggregate count nor its managed Boosters role establishes a member's count. [Discord Guild Member documentation](https://docs.discord.com/developers/resources/guild#guild-member-object)

## Deferred administrative policy

Suspend and reactivate decisions are separate from boost confirmation. Staff can identify excess usage in the existing record. Before adding a remediation workflow, the direction must approve which sheets may be affected, notice and grace periods, exceptions, and who may suspend or reactivate. This mission introduces no automatic selection, deadline, penalty or deletion. Suspending alone still consumes a slot. The existing Discord role-sync rules continue to react to existing approved, active, non-archived character state.
