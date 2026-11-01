# Mutant Lab — foundational architecture

Server-authoritative idle/tycoon core for Roblox. Strict Luau throughout, Rojo layout.

```
src/shared   -> ReplicatedStorage.Shared        pure logic, no Roblox APIs, unit-tested
  BigNumber    m×10^e numbers (to ~10^(9×10^15)), add/sub/mul/div/pow/log10/compare/floor
  Formatter    1.23K … 4.56UDc … 1.00Ce, long names (Unquinquagintillion), scientific 1.50e50,000
  Types        save schema + client view + announcement payload types
  GameConfig   rarities/odds, species, eggs, prestige, statues, passes, rate limits
  MergeRules   odds tables (shared with the drop-rate UI), rarest-first roll, child builder
  Economy      income, costs, investor gain, offline earnings
  Schema       defaults, load-time sanitising + migrations, strict save validation, serialise
  NetCodec     40-byte buffer snapshot codec
src/server   -> ServerScriptService.Server
  Main.server  remote wiring + player lifecycle
  Services/    DataManager, Guard, RateLimiter, MergeService, EconomyService, TradeService,
               Escrow, Monetization, Announcements, ClientSync, Remotes
src/client   -> StarterPlayerScripts            display-only HUD, interpolation, intents
tests/run.luau                                   pure-module unit tests (luau CLI)
```

## Key decisions

**Numbers.** `{ m, e }` with `1 ≤ |m| < 10` and an integer `e` stored as a double. That gives
O(1) maths with no allocation beyond the result, and it serialises to DataStore and remotes as two
doubles. The exponent is exact up to 2^53, far beyond the 10^50,000 requirement. Values are frozen
(immutable), and NaN or ±inf raises an error instead of reaching a save file. Digit strings were
rejected: an idle game needs about 15 significant digits, not 50,000.

**Persist facts, derive values.** Saves store what the player owns: mutant genes, tier, rarity,
statue counts and investors. They never store what it earns. Income and costs are recomputed from
`GameConfig`, so balance patches apply retroactively and there is no stored income field for an
exploit to tamper with.

**Server authority.** Clients send intents (`RequestMerge(idA, idB, useCatalyst)`). Each request
passes through `Guard`: the profile must be loaded, the request must fit the per-action token
bucket, and the handler runs inside `pcall`. Handlers then check argument types, ownership, escrow,
rules and affordability before touching data. Merge validation and commit run without yielding, so
the operation is atomic. RNG is a server-only `Random`. Repeated malformed or throttled requests
count as strikes, and too many strikes gets the player kicked.

**Persistence.** `DataManager` uses a session lock on top of `UpdateAsync`, wrapping every call in
`pcall` with retries and backoff:
- **Lock rules:** a save aborts if another server has taken the lock. A stale lock is taken over
  after 30 minutes or on the final load attempt.
- **Load and save checks:** loads go through `Schema.sanitize`, which repairs bad fields and refuses
  saves written by a newer schema version. Saves go through `Schema.validateForSave`, which is
  strict: invalid state is never written.
- **Failure handling:** a failed load kicks the player rather than handing out a blank profile that
  would overwrite their real save.
- **Saving schedule:** autosave runs every 60 seconds, and `BindToClose` saves everything on
  shutdown.
- **Studio:** without DataStore access, Studio falls back to an in-memory store and logs a warning.

**Offline earnings.** `lastSeen` is written by the server (`os.time()`) on every successful save.
On join, the player receives `rate × (now − lastSeen)` at 100%, clamped to between 0 and 7 days
(`OfflineCapSeconds`). Clock skew between servers never pays out negative or future time, and the
client clock is never involved. A crash costs at most the actions taken since the last autosave,
not offline income.

**Replication.**
1. `Snapshot` sends `{rp, rate, serverTime}` as a 40-byte buffer over an `UnreliableRemoteEvent` at
   1 Hz. The client draws `rp + rate × (GetServerTimeNow() − serverTime)` every frame, so the counter
   spins at frame rate (the "nanosecond tick" look) while the server only does 1 Hz of maths.
2. `ProfileSync` sends the lab contents with server-computed income. It is coalesced to at most
   once per frame.

**Merge odds.** Integer weights per million: Common 80%, Gold 17%, Rainbow 2.898%, Glitched
1 in 1,000, Cosmic 1 in 50,000.
- **Boosts:** a catalyst doubles every non-Common weight, and co-op merges multiply them by 1.5.
  Common never falls below a 10% floor.
- **Disclosure:** the UI renders drop rates from the same `MergeRules.getOdds` table the server
  rolls against, so the published rates always match the real ones.
- **Roll order:** the roll walks the table rarest-first, so floating-point slack resolves to Common.
- **Rarity floor:** a child never comes out below its weaker parent's rarity. Announcements use the
  rolled rarity and the odds actually used, so "1 in X" is always truthful.

**Announcements.** Rainbow and above go to everyone on the server. Cosmic also goes to every server
through MessagingService. Both are rate-limited server-wide and sent as structured payloads, so the
client builds the text.

**Trading and co-op.** Both use one session state machine: invite, negotiate, both ready, a 3-second
countdown, then execute.
- **Escrow:** offered mutants are locked, so they can't be merged, auto-merged or reset by Evolution
  mid-trade.
- **Offer changes:** any change clears both ready flags and invalidates the countdown.
- **Execution:** ownership, escrow and slots are re-checked without yielding, then both profiles are
  saved immediately.
- **Co-op:** each player adds one mutant of the same tier. There is one shared roll, and each player
  gets a child (two in, two out).
- **Known limit:** DataStore has no transaction across two keys. A server crash between the two
  post-trade saves could still duplicate items. Close it later with a trade ledger, or by writing a
  `pendingTrade` marker into both records before committing.

## Monetisation hooks
- Pass IDs and product IDs in `GameConfig` are `0` placeholders. Replace them with your real IDs.
- `ProcessReceipt` is idempotent (`PurchaseId` is stored in the profile) and returns
  `PurchaseGranted` only after a confirmed save. If the save fails, it rolls the grant back.

## Checks
```
TOOLS_DIR=/path/with/rojo+luau+luau-lsp+globalTypes.d.luau ./scripts/check.sh
```
This runs a `luau-lsp` strict type-check of `src` and `tests` against the Roblox definitions, then
the unit tests.
