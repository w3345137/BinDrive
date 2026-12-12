# NAS object sync service

The object protocol binds a client and a stable object ID to a revision.
Conditional create, replace, move, recoverable delete and change feed handling
live in the Linux implementation. For an interrupted operation, query its
original operation ID. A prepared mutation can resume with the same request
and digest. A missing receipt, conflicting revision or unknown descendant
does not authorize a new delete. A content digest alone is not a write permit.

The catalog serializes decisions. A separate operation lock stays held while
the catalog admits unrelated work during file verification. Directory scans
use a persisted subtree reservation. A failed lock re-entry returns a retryable
error without a commit. Protection copies are operation-specific and checked
before reuse. An external edit still blocks publication.

Run `go test ./...` on Linux for the full server suite. macOS excludes Linux
filesystem tests. Cross-client fixture tests require an explicit fixture.
These sources do not include machine credentials or a deployment profile.
Do not infer the enabled write policy of any server from this README.

## Earlier transport and baseline protocol notes

The notes below describe compatibility paths and earlier rollout constraints.

A first-time baseline import for a local cloud placeholder is now refused:
there are no local bytes with which to verify the NAS file. A placeholder may
be rebound only to an already accepted server object revision, checked with
the existing identity, parent, observation and pending-mutation guards. Exact
replay of an older committed import receipt remains supported for recovery;
that replay does not retroactively establish that an old path-only decision
was correct. A separate migration procedure is still needed for placeholders
without a trustworthy historical baseline.

Positive file-create/status receipts now bind the full canonical request digest,
stable source object ID, creation revision, filesystem identity, exact size and
SHA-256. `/v1/equivalent` deliberately retains only the equality observation;
it cannot provide commit identity or replacement authority. The canonical file
request encoding is unchanged, preserving existing request digests.

File status can complete a receipt after rename-before-receipt process death.
It takes the operation lock, verifies the original request, both directory pins,
the missing private stage name, the published stage inode and random marker,
and the complete content hash. It syncs directories and commits the receipt
transaction without creating or renaming a business file. Changed identity,
marker, content or parent remains held. A stage not yet published remains pending;
this is not an implementation of automatic resume for every interruption point.

### Existing-file adoption (create)

When a `create-file` request targets a path that already exists as a regular
file with exactly the requested size and SHA-256, and no live object owns that
path, the service adopts the existing inode instead of writing a second body.
The object is recorded under the requesting client/native ID with the existing
observation; the uploaded bytes are discarded after verification. Differing
content, a directory, a symlink, or an existing live object still returns
`ErrOccupied`. Adoption is replayable through the normal operation receipt.
This lets a client upload a path-preserving tree without duplicating bytes that
already exist on the NAS; it does not grant ownership by pathname alone.

## Lifecycle

`bindrive-syncd --initialize INPUT.json` accepts an explicit new installation
directory, share root, private listener, scope, client ID and **public** client
certificate. It creates the NAS private key locally, preserves a pinned root
identity, creates fresh ledgers and publishes `config.json` last. Existing or
incomplete installations are never reset. Initialization binds `nas-root`
read-only and sets `write_enabled=false`. The public `pairing.json` contains the
server certificate and service identity, never its private key.

`bindrive-syncd --supervise /absolute/config.json` holds an exclusive private
supervisor lock, launches a separately locked server and restarts an exited
child with bounded backoff. The child receives SIGTERM if its supervisor dies.
`config.json.runtime.json` reports process lifecycle, not authenticated readiness.
`--stop` verifies the locked process identity (PID, process start, executable),
requests graceful termination and waits for the lock to be released. It refuses
to force-kill an unrelated process based on a stale PID file.

The root-owned DSM `deploy/rc-template.sh` drops privileges to the configured
NAS user before start/stop. Render tokens with validated user/path strings;
the current installer accepts only ASCII account/path components without shell
metacharacters. The actual boot hook was installed and its restart path tested;
the NAS itself was not rebooted. Worker-crash recovery was tested, not recovery
from every possible supervisor/OS failure.

## Pairing and readiness

`GET /v1/health` requires a verified TLS client certificate and exact certificate
fingerprint bound to `X-Bindrive-Client`; `X-Bindrive-Scope` must match the opened
ledger. The reply binds protocol version, service ID, scope, capabilities and
write-enabled state. Root replacement or unavailable ledger returns failure.

The Mac's `NASServicePairingStore` stores the client PKCS12 and paired profile in
the shared, device-only data-protection Keychain. It rejects a different profile
instead of silently replacing a pin. The current in-memory PKCS12 import path
requires macOS 15; earlier supported OS versions need a separate implementation
before this service can be rolled out to them. Certificates currently have a
one-year lifetime; verified rotation remains future work. No auto-renewal or
automatic trust change is implemented.

The formal App source now exposes `--pair-nas-sync-service` (material on stdin,
requires paused sync) and `--diagnose-nas-sync-service`. The installed Build 710
has not received those CLI changes. This deployment used an explicitly signed
provisioning bundle with the matching existing provisioning profile, without a
File Provider plugin or installation over the production App.

The write-disabled handler rejects create/directory requests before parent
resolution or operation claims. Status can finish an existing receipt, and
equivalence can read an explicitly requested object. It cannot grant a fresh
create. Tests verified unauthorized clients, mismatched scope, changed root and
no ledger claim from a blocked write.

Deployment and migration evidence:
`../../docs/reviews/2026-10-31-paired-service-and-native-identities.md`.
The subsequent binary update and actual file-kernel tsnet check are recorded in
`../../docs/reviews/2026-10-31-file-kernel-and-writer-fence.md`. The original binary
is retained as `bindrive-syncd.before-file-kernel` beside the installed binary.
Configuration, pairing identity, ledgers and `write_enabled=false` were preserved.

### Versioned content (2026-10-31)

`POST /v1/content` accepts the original file request and
`X-Bindrive-Revision`. It requires exact authenticated scope/client, committed
operation ownership and the specified receipt revision. Read-only services may
serve content. The server validates the current parent, inode/ownership marker
and complete hash, creates an unlinked private snapshot, verifies source
stability, then streams that snapshot with `X-Bindrive-Receipt` (base64url JSON).
External changes cannot change bytes during streaming. Clients must validate
receipt identity, revision, complete size and SHA-256 before publication.
Uncommitted, replaced, changed, symlinked or unavailable versions are refused;
there is no fallback to the latest pathname. The health capability is
`versioned-content`. Snapshots are anonymous descriptors closed after transfer.

The installed NAS binary includes this endpoint; business writes remain disabled.
The previous binary is retained as `bindrive-syncd.before-versioned-content` in
the private service directory, in addition to the earlier file-kernel backup.

## External observations and object catalog schema 2

`/v2/observe` now includes optional `physical_id` evidence. The service reads a
filesystem handle where supported, or ext4's inode generation on the deployed
NAS (whose handle syscall returns ENOSYS). It never changes file xattrs/ctime to
create this evidence. Scope/root validation remains mandatory; this is not a
logical ID and is not a content version. Old observations without this field
keep their original canonical wire encoding and immutable receipts.

`POST /v2/refresh` takes an immutable `refresh` request, validates the previous
CAS revision and freshly observed identity/content, and atomically stores the
new object versions with an ordered refresh receipt. Directory moves retain the
existing native IDs of known descendants and validate each descendant's physical
identity. Existing records without identity can only acquire it at the unchanged
path when all old evidence still matches. Replacement by a different physical
object, unknown deletions, and pending/review mutations remain held for explicit
reconciliation. This endpoint changes only private metadata, so it is available
with business writes disabled. It does not preserve an old body that was already
changed by an external NAS writer.

`POST /v2/changes` takes `scope`, `client`, `after`, and `limit` (1–128), and returns
ordered receipts plus the next cursor. A cursor beyond the retained journal is
an error, not an empty successful page. Pages have a 24 MiB receipt budget. The
Mac must durably store a page before advancing its cursor and protect concurrent
local edits before publishing it to File Provider; transport receipt alone does
not establish native acceptance.

New catalogs use schema 2. Opening an existing schema 1 catalog remains supported
without migrating it. Refresh/feed capability is advertised only for schema 2.
After a verified independent SQLite backup, stop the daemon and explicitly run
`bindrive-syncd --migrate-objects-v1 CONFIG` with business writes disabled. The
migration holds both the supervisor and catalog locks, preserves all existing
object/import/mutation rows, and does not infer completion of old Mac queues.

### Change journal retention (schema 3)

Schema 3 adds `refresh_retention(client,floor)`. `--prune-changes CONFIG CLIENT BEFORE`
deletes receipts strictly older than `BEFORE` and raises the durable floor; it is a
maintenance command, run with the daemon stopped and business writes disabled.
A client cursor below `floor-1` receives `ErrResyncRequired`, never an empty page.
The client must reconcile a full manifest while protecting unsynced local edits.
`--migrate-objects-v1` upgrades a schema 1 catalog to 3 and an existing schema 2
catalog to 3; the name is historical. Retention windows and the scheduled prune
job are deployment policy, not hard-coded in the service.

Directory inventory uses a shared lock on the same retained catalog lock file;
imports, mutations, refreshes and schema migration retain exclusive access.
Concurrent inventories do not establish an atomic snapshot of the whole tree.
