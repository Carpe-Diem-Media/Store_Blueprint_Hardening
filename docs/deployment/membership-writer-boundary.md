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

## Performance & Scaling Review

This cold operator path uses one bounded connection and one catalog query
per successful invocation. It adds no application pool, recurring job, cache,
index or public endpoint. Fixture checks and file scans run only during the
isolated proof. The output consists of bounded status markers.

## Runtime Resource Safety Review

A dedicated VM exits after each invocation. The query has a five-second
timeout, the supervisor allows fifteen seconds and cleanup has a five-second
deadline. The fixture tests a detached child, process quiescence and session
closure. Sustained memory, GC, mailbox convergence and capacity are unmeasured.
