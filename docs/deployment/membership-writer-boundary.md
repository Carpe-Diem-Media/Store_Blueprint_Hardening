# Membership writer identity proof

JC-381 is a disposable Linux amd64 DEV/TEST proof. It grants no production
operator authority. Its sole database operation as the writer is a read-only
identity query. It cannot authorize an allocation, activate an entitlement or
accept payment evidence. JC-274 commercial behavior remains open.

## Run locally

Use an isolated Docker engine on a trusted development machine. The caller
needs Python 3, Git, tar, curl, Docker with init support, the locked Store
dependencies, Hex 2.6.0 and the Elixir 1.19 / OTP 28 Rebar installation.
From the repository root run `python3 scripts/ci/model_b_writer_fixture.py`.
The script creates its own containers and internal network. Never mount
credentials, the checkout or a Docker socket into a container. Do not run the
root provisioner or launcher on the host. The existing Model B role and SQL
suites run separately, before this proof in the same job.

The offline builder uses the digest in the fixture script, upstream OTP 28.3
and Elixir 1.19.5 OTP 28 archives with SHA-256 checks in the build script.
It compiles the locked dependencies in the builder. The fixture uses
`--with-ssl --with-ssl-rpath=no --disable-jit` to avoid unapproved OpenSSL
search paths and executable JIT memory mappings. It asserts interpreter
flavor and builds both releases. The production Dockerfile still selects
Store by default. The interpreter build is confined to this proof.

## Authorization and evidence

The runner installs Debian sudo before joining the private network.
Disposable root provisions three Linux accounts and a separate PostgreSQL 18
container. The host route requires SCRAM. The ordinary runtime must fail both
a credential-free direct exported probe and sudo impersonation. A separate VM
checks that the runtime login works and that the same password fails for the
writer, migrator and administrator on that route. Only the operator UID can use
the exact zero-argument sudo command. The supervisor drops supplementary
groups, GID and UID before running the protected bundled Elixir executable.
It uses a fixed clean boot without the stock release wrapper's cookie argument.
The writer has no ordinary runtime credentials. Its configuration is created
exclusively at 0600 in a private directory, then published root-owned at 0640
to the writer group after validation.

The probe checks the database, both identities, transaction mode, role flags
and memberships. While connected it checks the writer UID for TCP listeners
and unconnected UDP sockets, then reports executable mappings privately to
the supervisor.
The supervisor checks them against the installed native dependency closure.
A successful invocation prints only a fixed verification marker. Wrong and
empty passwords require server SQLSTATE `28P01`. A missing password is a
local refusal. No other error counts as authentication proof.

The supervisor reaps descendants until the kernel reports no children,
including on timeout. Docker init reaps helpers left by the ordinary VM. The fixture checks for
residual processes, including zombies, and database sessions before disposal. Any unexpected success, unsafe path, unverified
mapping or incomplete cleanup fails the proof. Stop and retain only sanitized
failure categories. Never widen trusted paths or emit credentials, raw process
arguments, environment values or database errors.

## JC-274 rollback profile

Run `python3 scripts/ci/model_b_writer_fixture.py --rollback` to include the
transaction proof. The no-argument command still runs the identity proof alone.
The Model B job runs the existing role and SQL suite first. The rollback profile
uses a fresh internal PG18 cluster and the same grants as the role suite.
A separate container stages migrations, applies the runtime grant files and
verifies the migration contract. It exits before either protected launch.

The harness first holds the synthetic Order row in another session. Only
SQLSTATE `55P03` from the explicit manifest helper on the verified backend
qualifies as `MANIFEST_LOCK_TIMEOUT` (exit 43). This refusal must leave no
writer session or data changes. The harness then releases the row and runs
the successful rollback case. Other timeout categories and generic failures
cannot satisfy the contention check.

The second operator command accepts no arguments. It starts only after the
identity checks and negative controls pass. Its script and shared test module
are installed under the protected release directory for this fixture alone.
It rejects inherited Repo configuration, starts one unnamed single-connection
pool and selects it in the calling process. The connection defaults to read-only
with a ten-second transaction timeout. The proof needs READ WRITE for row locks
and the synthetic line, and READ COMMITTED for a fresh snapshot after locking.
The transaction sets lock, statement, idle-in-transaction and transaction
timeouts to 1, 5, 5 and 10 seconds before reading the manifest.

The probe verifies the login, role flags, database, backend PID and transaction
ID. It checks Postgrex connection IDs across the actual manifest reads, one
explicit lock helper call, reread, one non-discounted line insert and Pricing
evaluation. The same backend constructs the `membership-tax-v1` object from
the selected rate and stored Order and line fields. PostgreSQL supplies the
JSON timestamps for the Order and rate window. A read-only bind of that object
checks the timestamp and full rate source against the fixture before rollback.
The line trigger can reacquire locks. Only the explicit rollback
result can pass. The caller restores the previous Repo and stops the pool.
An independent connection checks the ten fixture tables and writer sessions.
The fixture rejects surviving processes and removes its disposable resources.
No allocation is accepted. The proof grants no authority to commit, collect,
change a subscription or start a production writer.

## JC-274 synthetic acceptance

Run `python3 scripts/ci/model_b_writer_fixture.py --commit` only in the
disposable environment above. It reuses one isolated release build and runs
the rollback proof first. The failure and success cases each get a fresh
network, runner and PostgreSQL 18 cluster. The provisioner installs one fixed
zero-argument transaction command at a time. Each launch repeats the identity,
credential, native library and cleanup checks.

The fixture stages one 100-minor-unit USD line under the existing manifest
locks with no discount. A base and two add-ons share one evaluation line
and one persisted Order line. Their amounts are 60, 25 and 15 minor units.
The proposal lists them in reverse instance order. The writer binds each
child ID to its instance UUID before inserting the prepared rows.

The fixed proposal uses `MembershipFullCharge` to derive the target fingerprint
from the subscription UUID, UTC effective boundary and complete v2 component
descriptors. Every target instance must have exactly one charge mapping.
The accepted offer fingerprint identifies a separate Pricing revision.
Commerce checks the offer components, persisted lines and amounts independently.
A matching set of UUIDs does not authorize a purchase or a change to access.

Partial charges remain unsupported. They require an immutable Subscriptions
change or renewal decision identifying the full target, effective boundary and
chargeable instances. The scalar contract and the v2 codec lack that decision.
Pricing must own the accepted offer and calculation basis. Orders must bind
the selected instances to actual lines and immutable allocation evidence.
The writer cannot infer a delta from omitted mappings.

Separate clusters supply an enabled zero rate and
a 750-basis-point rate. On the positive case Pricing rounds 7.5 minor units
up to 8. Proportional floors give 4, 2 and 1. The 60-unit component has the
lowest binary instance UUID and gets the remaining unit. Independent readback
checks all three child amounts and mappings, the line, frozen tax evidence
and Order totals of 100 or 108. The command verifies the accepted
offer and derives the Pricing provenance fingerprint. The target digest
uses the synthetic subscription UUID, effective boundary in microseconds and
canonical v2 component descriptors. It excludes the snapshot source version.
A separate v1 allocation digest binds that target, Order, occurrence, offer
revision and fingerprint, currency, rule and binary-UUID-ordered component
amounts and mappings. No subscription or payment record is created.

The fixture builds a typed Commerce proposal internally. It supplies the
Order, occurrence, accepted offer revision and fingerprints, rule version
and 1–16 component mappings. It accepts no external values. Every marked line
must correspond to exactly one evaluation line, and conversely. Components
sharing a line must share its tax category. Preparation uses persisted
quantities, prices, timestamps and line identities. It checks the finalized
Order totals across all lines. It permits no adjustment or a single shipping
adjustment matching the quote already authenticated by Checkout. It rejects
discounts and other adjustments. Shipping
and shipping tax remain Order-level values. Each group receives only the tax
already attributed to its own line.

The isolated writer owns authentication, budgets and the outer transaction.
Commerce resolves all proposed keys for one Order in one statement snapshot.
An exact replay returns the stored headers and children in proposal order.
Omitted siblings, changed mappings or targets, and mixed accepted/new batches
conflict. Single-occurrence lookups still resolve only the requested key. On a
miss, Commerce derives the complete revision manifest, calls the lock helper
once and reads the manifest and occurrence evidence again. A concurrent
winner can now resolve as replay or conflict. Unrelated drift aborts fresh
work before staging. There is no Order-wide revision count limit.

The protected command calls the private Ash action
`OrderLineComponentAllocationSet.accept_complete` through
`Store.Orders.Facade.accept_complete_for_system/1`. The facade validates the
typed proposal before Ash casting. The action requires system authorization
and checks the active transaction's actual login, role flags, database,
isolation and timeouts. The ordinary runtime UID uses its own login to prove
denial through the facade, with forged system claims and with Ash
authorization disabled. The harness checks for zero writes in that transaction.

The isolated fixture checks the compiled proposal before writable work.
Read-only sessions only compare immutable evidence, even on a miss. The
provisioner installs `MembershipAllocationWriter` and `MembershipLineSource`
in the private release. The ordinary Store release excludes both scripts
and their BEAM modules.

Only a fresh classification stages lines after the complete Order lock and
recheck. The fixed command and TEST supply one typed presentation per mapped
line UUID with its positive Order-unique line number, SKU and product title.
Checkout takes these labels from the variant and product. The writer cannot
read Catalog. A real command would need authenticated purchase, line identity,
numbering and presentation evidence. An offer key cannot supply those facts.

The writer uses the finalized Order currency and checks the accepted offer
revision and fingerprint. Every definition contributes its gross amount once.
Components sharing a line must belong to one occurrence and agree on normalized
tax treatment. Each line has quantity one and zero discount. Pricing selects
enabled tax from the stored shipping jurisdiction and Order `tax_as_of`.
Commerce independently freezes the persisted line snapshots and reconciles
Order totals before allocation persistence.
The normal command accepts no callback, prepared result or fault switch.
The deferred control runs separately and alters the tax flag between
preparation and persistence to exercise the database check at COMMIT.

The writer binds every prepared header to the Order and occurrence,
checks each component mapping and assigns child IDs by instance. Replay
returns the stored identities and ignores proposed storage IDs. The writer
inserts every header and child before one acceptance update because the
immediate trigger validates the whole Order at statement end. Only the outer
COMMIT establishes success. The protected command still supplies one fixed
occurrence. Separate ordinary TEST connections exercise blocked contenders
and a two-revision batch, including rollback after a later failure. Those
tests do not establish concurrent protected invocation. All writes remain
fixture-only. No external input, production acceptance action or lifecycle
transition is enabled.

A second session holds a SHARE lock on the child table to block the nested
insert. The action rolls back on timeout before Ash wraps the database error.
The fixture requires exit 44 and a marker for SQLSTATE `55P03` from that
insert on the attested backend, no writer session and an unchanged snapshot.
The manifest contention control retains its separate exit 43.

The deferred failure case changes only the frozen tax-enabled flag. All inserts and
the acceptance update must succeed before the deferred tax trigger rejects
COMMIT with the expected check violation. The harness compares all ten tables
with their original contents. In the positive case, an independent connection
reads the committed line, header and three children.

For each rate the operator repeats the identical commit command in a fresh
session. Only the outer transaction result selects the fresh or retry marker.
The fixed retry must return the original set and all children through a single
immutable lookup between identity checks. The observer rejects any other
query there, including a manifest lock, rate read or write. The harness
compares the entire snapshot again. The ordinary TEST race still permits
manifest reads while a concurrent winner commits.

A separate read-only writer compares
the proposal with immutable evidence, returns the stored rows for an exact
replay and accepts reordered mappings. It rejects a changed target, a missing
component, swapped offer components and a changed evaluation-line mapping.
It never consults current rates. A final snapshot must match the committed
state. This evidence covers only the fixed synthetic case.

## Performance & Scaling Review

The cold identity path uses one bounded connection and one catalog query
per successful invocation. It adds no application pool, recurring job, cache,
index or public endpoint. Fixture checks and file scans run only during the
isolated proof. The output consists of bounded status markers.

The rollback profile adds one short-lived pool, two manifest reads, a lock
call and one Pricing evaluation for a fixed occurrence. One additional query
builds and checks the evidence for all marked lines together. The fixture adds
one read to check the JSONB round trip. The observer retains
only query categories and backend identifiers. It adds no production queries,
caches, workers or indexes.

Each authorized action adds one transaction identity query.
The acceptance fixture checks for prior evidence before and after locking
and inside preparation. Fresh staging reads the Order and rate candidates
once per batch and the accepted revision and components once per occurrence.
Preparation independently validates the persisted sources and Order totals. One header insert, three child inserts and one acceptance update follow preparation. Replay uses a single indexed occurrence
lookup with its children and immutable offer revision. Full-table snapshots
are confined to the disposable one-Order fixture.

## Runtime Resource Safety Review

A dedicated VM exits after each invocation. The query has a five-second
timeout, the supervisor allows fifteen seconds and cleanup has a five-second
deadline. The fixture tests a detached child, process quiescence and session
closure. Sustained memory, GC, mailbox convergence and capacity are unmeasured.
