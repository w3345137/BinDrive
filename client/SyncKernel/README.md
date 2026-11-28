# BinDrive unified sync kernel — implementation in progress

This Swift package is the replacement coordination core under development.
It is now a dependency of the formal Mac Auth framework, with file/directory
creation adapters and the existing pinned mutual-TLS transport. **Production
dispatch and File Provider callbacks have not switched to this ledger.** Do not
switch the legacy journal schema or unpause production on these tests alone.

The design and migration decision are in
`../../docs/reviews/2026-10-31-sync-architecture-review.md`.
Retain the existing File Provider domain, published IDs, placeholders, download
and eviction behavior. Existing NAS service and capture infrastructure are to
be adapted to this ledger; do not retain a parallel mutation path for an object.

## Implemented contracts

- One durable SQLite ledger per scope/domain. Native and observation requests
  are aliases of the same object/generation/action. All capture references stay
  protected, including references from coalesced ingress.
- New generations compare the previously observed current operation. Read that
  head **before** observing/capturing a new generation; a rejected admission must
  reobserve, not retry with a freshly read head and the old capture.
- Per-object ordering and confirmed-parent eligibility. Unrelated objects can
  progress while one operation is unresolved. No lease is stolen on a timer.
- Mark sent durably before network I/O. Ambiguous failure permits only status
  query, never blind create replay. The adapter must prove server operation ID,
  request binding and commit evidence; path existence is insufficient.
- Remote receipt and projection outbox share a transaction. Outbox records are
  refresh hints: a consumer rereads current object state in its own guarded
  projection transaction, rather than applying an old payload blindly.
- Finder acknowledgement is separate and binds to the exact generation and
  remote revision. Ledger confirmation alone never authorizes eviction.
- Scheduling epoch retirement refuses unresolved/in-flight requests, archives
  queued work and retains captures. It does not clear Finder work or legacy DBs.
- Three-way plan rules distinguish unknown absence, placeholders, identity,
  version and content. Migration scans cannot propagate deletion. Equal hashes
  alone do not establish a provider identity or verified imported baseline.
- Directory transport requests persist the original client and NAS parent ID
  before sending. Recovery uses only that binding. Exact Go/Swift wire digest,
  remote ID, receipt kind and revision are checked before acknowledging the NAS.
- File creation uses the same durable binding, additionally checking exact
  byte count and SHA-256. The upload uses a private verified copy of an already
  protected capture, not a live Finder URL. An equality observation cannot be
  decoded as a positive file receipt. Lost replies recover through status with
  the persisted binding, without reopening or resending the body.
- `BinDriveCore.SyncWriterFence` provides cooperating processes with a held
  shared permit and an exclusive mode transition through `quiescing`. The
  Auth execution entry points retain a kernel permit through receipt persistence;
  legacy coordinator initialization/start/stop, native mutation callbacks and
  legacy Synology mutation methods retain legacy permits. This source is built
  but **not installed in the production Mac App**. An old binary that does not
  understand the fence, or an unresolved remote FileStation task, is not stopped
  by creating a lock file. External quiescence is still required for cutover.

Ledger schema 7 includes a persistent ledger UUID, native payload references and
per-operation publication context, durable retry scheduling, independently persisted baseline import intents/receipts, current object versions and durable multi-step native change intents. Opening an older development ledger requires
the matching explicit `migrateV1` through `migrateV6` flag, after matching its
exact original schema and scope. Migration is transactional and preserves
operations, captures and transport bindings. Production and earlier evidence
databases remain untouched; this is not the legacy App DB.

Native callback bodies are retained before identity lookup and admission, and
have a synced capture sidecar for recovery if admission fails. Both callback
and current local bodies remain protected when they differ. Admission coalesces
only the same native identity/generation/work and preserves all capture
references. `retainedCaptureIDs()` includes unbound bodies; operation capture
counts alone must never drive cleanup. Directory admission carries the same
durable publication context. The formal File Provider create callbacks now route through this adapter when
the explicitly migrated kernel owns the catalog. This source is not installed
or enabled in the production Mac domain. Conditional modifications and deletions use verified imported objects. A combined
rename/content edit is one durable native intent with ordered move and replace
steps. Interrupted callbacks retain the original version token and protected body;
background recovery completes the same steps without acknowledging native acceptance.

`NASKernelNativeAdapter.project` delivers positive receipts to the existing
catalog while preserving the native published ID separately from the NAS
service object ID. Catalog rows, projection identity and deferred native facts
commit atomically. The outbox is acknowledged afterward; reopening/replaying
does not mint another published ID. A different ledger or remote identity,
occupied path, changed parent or stale projection cannot overwrite current
state. Catalog activation is explicit under a kernel writer permit and requires
external quiescence. Legacy refresh/import/mutation/response methods reject an
activated catalog, including inside write transactions. The production catalog
has not been activated, and pre-existing rows are not automatically adopted.

`prepareNativeResponse` checks the exact retained callback body, current head,
observed generation and delivered projection. It does **not** set native_ack,
prove that File Provider accepted a callback, or clear the catalog's native
confirmation requirement. Local observations cannot acknowledge native work.

`CommonBaseline` and capture IDs are trusted adapter inputs. This package does
not yet validate baseline provenance or own capture lifecycle. Generation
tokens are opaque, not ordered timestamps. A production adapter must preserve
these contracts; the type names alone are not evidence of safe integration.

## Shadow tools

From the repository root:

```sh
swift test --package-path client/SyncKernel --scratch-path client/work/sync-kernel-build
python3 -m unittest discover -s client/SyncKernel/Tools -p 'test_*.py' -v
client/work/sync-kernel-build/debug/bindrive-sync-plan --help
```

`Tools/legacy_shadow.py export` reads explicitly supplied legacy databases in
query-only transactions and creates a private new evidence directory. It covers
queued/retry/blocked/retained, with all source counts and exclusions recorded.
It is not a full backup or a cross-database atomic snapshot.

`bindrive-sync-plan --inspect-local --root ROOT --input paths.jsonl` inspects
Mac metadata with no-follow event-only handles, stopping at dataless ancestors.
`services/nas-sync-core/cmd/bindrive-observe` is the Linux metadata-only partner,
bounded to 20,000 paths. The NAS physical identity is observation evidence only,
not a stable published ID. Neither tool establishes an atomic cross-end view.

Redirect per-item outputs to private files; do not paste business paths into
logs. `legacy_shadow.py combine` validates coverage and the source digest and
builds inputs without importing old catalog IDs as current authority.
`verify_captures.py` checks existing private captures against legacy MD5 while
computing SHA-256; it never reads the original CloudStorage bodies. Verification
does not make a second backup or authorize retirement of those captures.

The planner creates/resumes only its own private shadow SQLite database. It
checks both passes' input digest and exact unique item count before declaring
the scan complete. Replaying a completed scan with changed evidence fails.

## Remaining production work

1. Formal ingress adapter: stable native IDs, protected content, atomic-save
   handoff, dual-writer exclusion and actual catalog/Finder projections.
2. Complete the existing NAS protocol beyond file/directory creation and status:
   conditional edits, moves, recoverable deletion and change feed. The installed
   helper provides the formal tsnet route; the persistent paired NAS service is
   now running with business writes disabled. Verified certificate rotation and
   macOS 14 pairing support remain to be implemented.
3. Establish verified import decisions from current two-end evidence and
   original ID mappings. Resolve historical moved/duplicate paths separately.
4. Verify a recoverable backup, retire legacy scheduling under a common writer
   fence, then transfer a complete subtree. Never simply delete uploads.sqlite.
5. Validate historical business files and the full lifecycle in the official
   domain, including lost replies, restart, continuous editing, downloads and
   space release, before expanding the cutover.

Status recovery can confirm a file published before a NAS crash using the
durable stage identity, ownership marker, exact bytes and parent pins. An
interrupted request that never published remains held; an explicit safe resume
protocol and recovery scheduling are still required. No timeout turns absence
into a new operation or discards a protected capture.

The current shadow output deliberately holds uncertain items. It must not be
described as restored synchronization or queue clearance.

Earlier directory integration progress:
`../../docs/reviews/2026-10-31-directory-protocol-integration.md`.

The live networking check is resolved through the installed tsnet helper,
using `NASServiceClient(tsnetRuntime:pairedNASHost:...)`. The original temporary
listener was stopped. A subsequent persistent service deployment, Keychain
pairing and read-only native identity inventory are recorded in
`../../docs/reviews/2026-10-31-paired-service-and-native-identities.md`.
Current evidence and installation scope:
`../../docs/reviews/2026-10-31-tsnet-channel-and-migration.md`.
File-kernel execution, receipt recovery and common-writer source wiring:
`../../docs/reviews/2026-10-31-file-kernel-and-writer-fence.md`.
Native body retention and catalog projection integration:
`../../docs/reviews/2026-10-31-native-ingress-and-catalog-projection.md`.

`Tools/migration_checkpoint.py` saves independently consistent SQLite backups
and APFS clones of all private Captures/NativeCaptures. It verifies independent
inodes, resident regular files, SHA-256, database integrity and source stability.
A partial run has no complete manifest. It never reads CloudStorage originals;
this recovery point cannot prove that newer original edits are captured.

`Tools/prepare_migration.py` accepts a verified checkpoint and stages old queue
records plus every native payload obligation, including responseReady and
unlinked records. Referenced bodies are rechecked against legacy MD5 and backup
SHA-256. It does not enqueue operations, import an identity, acknowledge Finder,
clear the old queue or remove captures. Its staged manifest binds all evidence
digests for the future production ingress adapter.

`NASNativeIdentityInventory` (in the Mac Auth adapter) joins metadata-only local
observations to system File Provider IDs in bounded batches. It verifies domain
and unchanged local generation, stops at placeholder ancestors, and stops a
batch after a timed-out system query. A root supplied by the installed host can
be used by a signed diagnostic bundle; failed identity lookups are not deletion
proof. `Tools/migration_identity_review.py` validates complete evidence coverage
and identifies remaining NAS/parent/current-generation proofs. Neither assigns
NAS ownership nor makes a migration record executable.

## Formal runtime and exact-version content

`NASKernelSession` opens only an existing, exact-schema ledger with matching
scope/domain/ledger catalog ownership and a held kernel permit. It does not
create a production ledger, migrate one on startup, or activate a catalog.
The menu-bar runtime selects this worker only in kernel mode, owns its security
scope, and cancels/joins it on pause or shutdown. Read-only/old-capability health
cannot claim new work. Each operation's backoff survives restart, uncertain work
only queries its original binding, and targeted callbacks never claim unrelated
work. Exit recovery requires PID plus process start identity. Outbox replay is
independent of network health and rotates past held projection batches.

File Provider downloads for projected files request `/v1/content` using the
original request and committed revision, verify complete size/SHA-256 plus the
receipt, and check the catalog has not changed before returning bytes. Imported
legacy rows without a kernel projection retain the existing FileStation version
contract. Callback delivery may clear only its exact catalog deferred-content
fact. It does not set kernel `native_ack` or establish independent OS acceptance.

`Tools/migration_handoff.py` joins hashed staging/native/NAS evidence into parent
requirements and retained native obligations. Its output is historical and
non-executable. Fresh observations, verified parent imports, conditional CRUD,
actual native acceptance verification and joined legacy shutdown still block
queue retirement. No evidence directory is a capture cleanup allowlist.

## Existing-object baseline and conditional mutation work

`NASKernelBaselineImporter.importWithAncestors` plans the existing catalog chain
root-first and rechecks the public File Provider domain/IDs and local generations.
Materialized file bodies are independently protected and compared by SHA-256;
placeholders are observed without hydration. Missing or inconsistent parents are
held, not invented. Schema 5 preserves the exact import decision before network
I/O and validates the NAS receipt against freshly reobserved endpoints. These
imports do not acknowledge native work or retire legacy queues.

`NASObjectProtocol` and the optional NAS v2 object catalog implement baseline
import, conditional replace/move/delete and new-object creation. The NAS journal
retains old objects, plus independent fsynced file copies for replace/delete so
an external writer holding the original inode cannot damage the sole backup.
Nonempty deletion requires the exact previously known subtree digest and checks
all physical descendants; unknown NAS children block the operation. Directory
moves preserve imported descendant identities. Case/normalization collisions
are rejected. Recovery resumes only the exact persistent operation.

The v2 transport has passed a real tsnet/mTLS scratch-directory test, using
synthetic native IDs. Mac v2 admission, current-version tracking, catalog projection, exact-version
content downloads and durable native callback recovery are implemented in source.
The actual tsnet fixture exercises these through the ledger and catalog, including
a lost mutation reply. The production deployment state is recorded separately in
`memorys/project-memory.md`; these tests do not establish real Finder acceptance.
Remote change discovery, production baseline import and legacy obligation handoff
are still required before the full cutover.
`Tools/baseline_plan.py` creates a read-only SQLite snapshot and a parent-first
observation plan; catalog IDs in that plan are not public native identity proof.

### NAS external-change transport (2026-11-01; Mac ingress still pending)

`NASObjectRefresh` validates the NAS schema-2 immutable refresh request and
before/after receipts, including full content hashes, stable physical identity,
descendant paths/revisions, client/scope and monotonic feed cursors. A Linux NAS
receipt is retained as an isolated wire-format test vector. `NASServiceClient`
uses the existing paired tsnet/mTLS transport for refresh/feed and version-bound
content download. The NAS service is deployed with business writes disabled.

File Provider file `cTag` is now the full SHA-256 content version; `eTag` remains
the CAS revision. A rename changes metadata while retaining the body version.
Catalog records explicitly distinguish this scheme from the earlier prototype,
whose missing scheme retains the old `cTag == eTag` decoding contract.

The Mac ledger remains schema 7. Durable incoming-event storage, cursor handling,
local-conflict admission and unified catalog-outbox publication are **not yet
connected** to the formal scheduler. The real transport fixture confirms NAS
external edits/moves and downloads, not production Finder synchronization.
