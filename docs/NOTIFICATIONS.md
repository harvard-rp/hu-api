# Character events and notifications

## Transactional outbox

PostgreSQL captures character updates and reopening changes in the originating transaction. Each event creates one inbox entry for the character owner and one pending Discord delivery. A failed transaction leaves none of these records. The migration does not replay historical transitions. No reviewer or staff-wide broadcast is implied by a submission or reopening request.

| Transition                 | Event kind                      | Dedupe source      |
| -------------------------- | ------------------------------- | ------------------ |
| Submission or resubmission | `character_submitted`           | New sheet revision |
| Corrections requested      | `character_changes_requested`   | Review ID          |
| Approval                   | `character_approved`            | Review ID          |
| Refusal                    | `character_rejected`            | Review ID          |
| Archival due to refusal    | `character_archived`            | Review ID          |
| Reopening requested        | `character_reopening_requested` | Request ID         |
| Reopening accepted         | `character_reopening_accepted`  | Request ID         |
| Reopening declined         | `character_reopening_declined`  | Request ID         |

The key is unique by event kind and source. A refusal that archives the sheet records both events. Approval includes the resulting House UUID when applicable. Notifications contain no sheet content, review feedback, reopening reason or justification, external document link, or staff identity. The existing character detail and history endpoints remain the source for the current state and private feedback.

Events, the inbox and delivery state are in the non-exposed `private` schema. The trigger writer can append rows through RLS. The authenticated Data API exposes a bounded inbox RPC only. It checks the current session, the linked player, ownership and recette admission. Read-only recette admits listing and counting. Marking a notification read requires staff mode and remains an owner operation without an HRP capability. Closing recette blocks all three. Adding or reading notifications grants no character or HRP permissions.

## HTTP API

Use a Supabase access token in the `Authorization: Bearer` header for each call. Successful responses use JSON and return `Cache-Control: no-store`. OpenAPI is served at `/openapi.json`.

| Method and path                                      | 200 response            |
| ---------------------------------------------------- | ----------------------- |
| `GET /api/v1/notifications?limit=20&before=<cursor>` | `{ items, nextCursor }` |
| `GET /api/v1/notifications/unread-count`             | `{ unreadCount }`       |
| `PATCH /api/v1/notifications/{notificationId}/read`  | `{ id, readAt }`        |

Each item contains `id`, `kind`, `characterId`, `houseId`, `createdAt` and `readAt`. Timestamps use ISO 8601. `houseId` and unread `readAt` are nullable. Lists are newest first with a UUID tie-breaker. The optional `limit` is 1–50, with a default of 20. Use the last response's `nextCursor` as `before` and stop when it is null. New items can arrive while paging. Reload the first page to see them. Read receipts do not change ordering. The PATCH has no request body and always returns the original read timestamp on repetition.

Malformed inputs and invalid or foreign cursors return `400 INVALID_NOTIFICATION_REQUEST`. A missing or invalid session returns `401 UNAUTHENTICATED`. An unlinked or non-admitted account returns the existing `403` character access errors. Marking an unknown or foreign notification returns the same `404 NOTIFICATION_NOT_FOUND`. An unavailable dependency or a disallowed recette mode returns `503 SERVICE_UNAVAILABLE`.

## Discord consumer contract for hu-bot

Use a dedicated PostgreSQL connection with TLS verification and a separately provisioned login that can assume `hu_notification_consumer`. The migration creates the group with `NOLOGIN` and provisions no login, password or membership for the bot. The role has execute access to the two functions below and has no direct table privileges. These functions are outside the Data API. The API Worker continues to use the publishable key and user JWT.

1. In a short read-committed transaction, assume the consumer role and call `notification_dispatch.claim_discord(batch_size => 10)`. Commit before using the returned rows. Use batches of 1–25, bounded by the number of messages the bot can handle within two minutes.
2. The claim returns `event_id`, text `discord_id`, `lease_token`, `attempt` and `lease_expires_at`. Concurrent consumers skip locked rows. New claims are available only in recette staff mode and for a currently admitted linked player. Closing recette or revoking admission stops new claims once the change commits. It cannot recall work already leased to a sender.
3. DM the account a fixed message such as “Une notification vous attend dans votre espace personnel.” Use only an operator-configured campus URL if a link is included. Keep mentions disabled. Keep delivery credentials, snowflakes, lease tokens and remote response bodies out of logs.
4. In another short transaction call `notification_dispatch.finish_discord(event_id, lease_token, outcome, retry_after_seconds)`. A `false` result means the lease is stale, expired or already completed. Discard that result and let the queue own any retry.

| Outcome        | Use                                                                                                                                                                                                                               |
| -------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `sent`         | Discord confirmed message creation.                                                                                                                                                                                               |
| `retry`        | Timeout, transient network problem or Discord 5xx.                                                                                                                                                                                |
| `rate_limited` | Discord 429. Round the server's retry delay up to seconds, minimum 1, and honor global limits in the consumer. The SQL value is bounded to 86,400 seconds. For a longer global delay pause polling locally until the window ends. |
| `permanent`    | A definitive non-retryable outcome such as closed DMs.                                                                                                                                                                            |

Retries use exponential delay starting at 30 seconds. An abandoned lease becomes available after two minutes. Each claim consumes one of eight attempts, including worker crashes. Exhausted or permanent failures remain visible to database operators through aggregate counts and bounded outcome labels. Investigate the underlying condition and the possibility of a successful send before any manual replay. Inbox delivery is independent from Discord state, and marking an inbox item read does not cancel a queued DM.

The database deduplicates events and guards queue updates with lease tokens. Discord delivery can repeat if Discord accepts a message and the confirmation is lost. The consumer should use the event UUID encoded in base64url without padding as a stable 22-character nonce and set `enforce_nonce` when creating a message. Discord checks that nonce only over a short window, so it cannot ensure exactly-once delivery. See [Create Message](https://docs.discord.com/developers/resources/message#create-message) and [Rate Limits](https://docs.discord.com/developers/topics/rate-limits).

No bot job, Discord call or new hosted service is installed by this change.

## Verification

From the repository root, use the existing `pnpm supabase:start`, `pnpm supabase:reset`, `pnpm test:integration`, `pnpm test:auth:local` and `pnpm test:concurrency` commands against a disposable local stack. The SQL notification suite exercises rollback, pagination, permissions and leasing. The Auth suite issues real local JWTs and uses actual character operations and PostgREST. The regular unit suite stubs the upstream transport for HTTP validation and error handling. Discord delivery completion is simulated in PostgreSQL tests.

## Recipient identities and staff alerts

The 20261129140000 migration keeps each existing owner notification ID equal to its event ID. Existing read receipts, attempts, backoff, active leases and completed states retain their values. It does not backfill staff alerts. Each new staff recipient gets a separate notification and delivery UUID. The uniqueness key is the event and recipient. A staff UUID is also the Discord nonce source and the lease acknowledgment target.

On submission and resubmission, the transaction fans out to admitted recipients with `characters.review`. A reopening request fans out to admitted recipients with `characters.reopen`. Both exclude the sheet owner. RLS and the delivery claim check the relevant current capability independently. The inbox checks session and admission, and Discord claims check staff mode and admission. Revoked alerts remain stored and are hidden and unclaimable while access is missing. Granting the capability again can make an existing alert eligible. An already claimed lease can still complete.

The three `/api/v2/notifications` routes mirror v1, with `audience` added to each list item. Values are `player`, `staff_review` and `staff_reopen`. Unread counts and read receipts use the same authorized scope as the respective list. The v1 routes keep their owner-only response and cursor contract. An invalid or hidden cursor remains indistinguishable from one belonging to another user.

`notification_dispatch.claim_discord_v2(batch_size)` returns `delivery_id`, `discord_id`, `lease_token`, `attempt`, `lease_expires_at`, `kind`, `character_id`, `event_created_at` and `audience`. The current consumer continues to use `finish_discord`, passing the recipient-specific delivery UUID. The original claim RPC continues to return owner jobs and legacy IDs. Use delivery UUIDs in canary filters or incident queries. Filtering by event UUID can include several staff recipients.
