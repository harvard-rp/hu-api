# Discord RP role source

PostgreSQL is authoritative for RP and House roles. The projection returns the union of eligible character kinds and the Houses assigned to eligible students. Eligibility requires `approved` validation, `active` use and no archival timestamp. It reads the stored House assignment after approval and does not infer a House from player text, an OAuth claim or a Discord role. Every in-scope player gets one access key: `access:pass_rp` when at least one character is eligible, otherwise `access:no_sheet`. The role and House union is independent of that choice. Only players registered in PostgreSQL are in scope.

Migration `20261129150000_role_sync.sql` creates a non-exposed schema. `hu_role_sync_reader` owns the restricted functions, has no login or BYPASSRLS, and can read only the required columns. A separate operator-provisioned login assumes `hu_role_sync_consumer`. It can execute the two RPCs below through a dedicated verified-TLS connection.

| Function                                                  | Contract                                                                                                                                            |
| --------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| `role_sync.player_page(after_id uuid, page_size integer)` | At most 100 player UUIDs and Discord IDs in ascending UUID order, strictly after the cursor. Use a null cursor for the first page.                  |
| `role_sync.desired_roles(target_id uuid)`                 | Discord ID, one access key followed by unique sorted role and House keys for one registered player. A missing player returns no row and is skipped. |

In addition to the access key, the projection can include `rp:student`, `rp:teacher`, `rp:staff_member`, `rp:citizen` and `house:<catalog-slug>`. Unrecognized keys block reconciliation for the player so a client cannot remove roles using an incomplete mapping. The reader does not see narratives, contact details, Auth sessions, reviewer data or staff capabilities. It grants no Data API access and has no write contract. The notification schema and technical login remain independent.

Use the SQL test suite and the bot's TLS integration suite against a disposable local database. The bot integration consumes this projection with the actual restricted login and simulates Discord requests.

## Recette enrolment

During recette, a player must be linked to a Supabase Auth account in both `recette.allowed_users` and the separate operator-maintained `recette.role_sync_participants` table. The latter starts empty. Only `staff` mode permits reconciliation. Closed and read-only modes return no candidates, including on the final lookup of a previously paged candidate. The result for an out-of-scope player is no row. An enrolled player with no eligible character returns only `access:no_sheet`. Migration `20261129170000_role_sync_access.sql` changes the projection and leaves admission and enrolment in place. Coordinate the bot update with the migration and pause role sync during the cutover.

Revoking admission deletes the corresponding enrolment. Readmission alone does not resume synchronization. Removing an enrolment stops future changes and leaves Discord roles as they stand. Reconcile a single explicitly authorized test account first. The database check and the external Discord request are separate operations, so a request already in flight may finish after revocation.
