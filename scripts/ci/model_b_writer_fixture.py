#!/usr/bin/env python3
"""Build and exercise the DEV/TEST identity boundary in disposable containers."""

from contextlib import ExitStack
import ipaddress
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import time

BUILDER = "docker.io/library/buildpack-deps@sha256:12b4d0a69e0002629fb1cafcbee44d46724901150c1c48730c80a7c3fc301032"
POSTGRES = "postgres@sha256:5a5a84b19854a9ffaa54082c166ff4ec27473a361e496e5ea167f298f2da9722"
PROOF = "/root/store-proof"
DATABASE = "model_b_role_proof"


def docker(*args, data=None, timeout=120):
    result = subprocess.run(["docker", *args], input=data, capture_output=True,
                            text=True, timeout=timeout)
    if result.returncode:
        raise RuntimeError(f"disposable Docker {args[0]} failed")
    return result.stdout.strip()


def container(stack, *args):
    cid = docker("run", "--rm", "--pull=never", "--platform", "linux/amd64", "-d", *args)
    stack.callback(docker, "stop", "--time", "2", cid)
    return cid


def transfer(source, target, directory):
    # Stream archives without a host bind mount or an intermediate release file.
    with subprocess.Popen(source, stdout=subprocess.PIPE) as archive:
        result = subprocess.run(["docker", "exec", "-i", target, "tar", "xf", "-",
                                 "--no-same-owner", "-C", directory], stdin=archive.stdout,
                                capture_output=True, timeout=180)
        archive.stdout.close()
        if archive.wait() or result.returncode:
            raise RuntimeError("fixture transfer failed")


def build(stack):
    cid = container(stack, "--network", "none", "--read-only", "--cap-drop", "ALL",
                    "--security-opt", "no-new-privileges", "--user", "65534:65534",
                    "--pids-limit", "2048", "--memory", "14g",
                    "--tmpfs", "/work:rw,exec,nosuid,nodev,size=9g,uid=65534,gid=65534,mode=0700",
                    "--tmpfs", "/tmp:rw,exec,nosuid,nodev,size=512m,mode=1777",
                    "-w", "/work", "-e", "HOME=/work", "-e", "LANG=C.UTF-8",
                    BUILDER, "sleep", "3600")
    docker("exec", cid, "mkdir", "-m", "700", "store", ".mix")
    with tempfile.TemporaryDirectory() as temp:
        for repo, tag, asset in [("erlang/otp", "OTP-28.3", "otp_src_28.3.tar.gz"),
                                 ("elixir-lang/elixir", "v1.19.5", "elixir-otp-28.zip")]:
            subprocess.run(["curl", "-qfsSL", "--proto", "=https", "--proto-redir", "=https",
                            f"https://github.com/{repo}/releases/download/{tag}/{asset}",
                            "-o", str(Path(temp) / asset)], check=True, timeout=600)
        transfer(["tar", "cf", "-", "-C", temp, "."], cid, "/work")

    # Use existing locked inputs only. Never send .hex, Git credentials, .env or _build.
    mix = Path(os.environ.get("MIX_HOME", Path.home() / ".mix"))
    transfer(["tar", "cf", "-", "-C", str(mix), "archives/hex-2.6.0",
              "elixir/1-19-otp-28/rebar3"], cid, "/work/.mix")
    files = subprocess.check_output(["git", "ls-files", "-z", "--", "mix.exs", "mix.lock",
                                     "lib", "config", "priv", "rel", "assets"])
    inputs = set(os.fsdecode(files).rstrip("\0").split("\0"))
    inputs.update({"lib/store/orders/membership_writer_boundary.ex", "rel/membership_writer/env.sh.eex"})
    transfer(["tar", "cf", "-", *sorted(inputs)], cid, "/work/store")
    transfer(["tar", "cf", "-", "--exclude=.git", "--exclude=_build", "--exclude=*.beam",
              "--exclude=*.so", "--exclude=.env*", "deps"], cid, "/work/store")
    hero = Path("deps/heroicons/.git")
    docker("exec", cid, "git", "init", "-q", "store/deps/heroicons")
    transfer(["tar", "cf", "-", "-C", str(hero), "HEAD", "objects", "refs",
              *(["shallow"] if (hero / "shallow").exists() else [])],
             cid, "/work/store/deps/heroicons/.git")
    docker("exec", cid, "git", "-C", "store/deps/heroicons", "remote", "add",
           "origin", "https://github.com/tailwindlabs/heroicons.git")
    print("Building isolated Store releases", flush=True)
    docker("exec", "-i", cid, "bash", "-s",
           data=Path("scripts/ci/model_b_writer_build.sh").read_text(), timeout=2400)
    return cid


def prepare_runner(stack, network, builder):
    runner = container(stack, "--init", "--pids-limit", "768", "--memory", "3g",
                       BUILDER, "sleep", "900")
    docker("exec", runner, "bash", "-ec", """
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get --no-upgrade -y --no-install-recommends \
            install sudo=1.9.16p2-3+deb13u9 libapparmor1=4.1.0-1
        visudo -c
        install -d -m 0700 /root/store-proof
    """, timeout=240)
    docker("network", "disconnect", "bridge", runner)
    docker("network", "connect", network, runner)
    transfer(["docker", "exec", builder, "tar", "cf", "-", "--exclude=store/releases/COOKIE",
              "-C", "/work/store/_build/prod/rel", "store", "membership_writer"], runner, PROOF)
    transfer(["tar", "cf", "-", "-C", "scripts/ci", "model_b_writer_boundary.py",
              "model_b_writer_launcher.py"], runner, PROOF)
    return runner


def address(cid):
    ip = docker("inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", cid)
    return str(ipaddress.IPv4Address(ip))


def exercise(stack, network, runner, *, profile=None, positive=False):
    admin, writer, runtime = (secrets.token_urlsafe(40) for _ in range(3))
    pg = container(stack, "--network", network, "--network-alias", "jc381-scram-proof",
                   "--tmpfs", "/var/lib/postgresql:rw,mode=0755", "-e", f"POSTGRES_DB={DATABASE}",
                   "-e", "POSTGRES_INITDB_ARGS=--auth-local=scram-sha-256 --auth-host=scram-sha-256",
                   "-e", "POSTGRES_HOST_AUTH_METHOD=scram-sha-256", "--entrypoint", "bash",
                   POSTGRES, "-ec", """
        umask 077
        mkfifo -m 600 /run/input-pg
        IFS= read -r POSTGRES_PASSWORD </run/input-pg
        unlink /run/input-pg
        export POSTGRES_PASSWORD
        umask 022
        exec docker-entrypoint.sh postgres -c log_statement=none -c log_min_error_statement=panic
    """)
    docker("exec", "-i", pg, "bash", "-ec", """
        for i in {1..100}; do
            if test -p /run/input-pg; then exec cat >/run/input-pg; fi
            sleep .05
        done
        exit 1
    """, data=admin + "\n")
    docker("exec", pg, "bash", "-ec", """
        for i in {1..100}; do
            if pg_isready -h 127.0.0.1; then exit 0; fi
            sleep .3
        done
        exit 1
    """)

    def sql(statement):
        return docker("exec", "-i", pg, "bash", "-ec",
                      "IFS= read -r PGPASSWORD; export PGPASSWORD; "
                      "exec psql -w -XqAt -v ON_ERROR_STOP=1 -U postgres -d model_b_role_proof",
                      data=admin + "\n" + statement)

    sql(f"""CREATE ROLE model_b_owner NOLOGIN;
        CREATE ROLE model_b_migrator LOGIN NOINHERIT;
        GRANT model_b_owner TO model_b_migrator;
        CREATE ROLE model_b_runtime LOGIN NOINHERIT PASSWORD '{runtime}';
        CREATE ROLE model_b_allocation_writer LOGIN NOINHERIT PASSWORD '{writer}';
        ALTER DATABASE model_b_role_proof OWNER TO model_b_owner;
        REVOKE ALL ON DATABASE model_b_role_proof FROM PUBLIC;
        REVOKE ALL ON SCHEMA public FROM PUBLIC;
        GRANT CONNECT ON DATABASE model_b_role_proof TO model_b_allocation_writer, model_b_runtime;""")
    if (not sql("SHOW hba_file").endswith("/pg_hba.conf") or
            sql("SELECT bool_and(error IS NULL AND auth_method='scram-sha-256') "
                "FROM pg_hba_file_rules") != "t" or
            sql("SELECT left(rolpassword,14)='SCRAM-SHA-256$' FROM pg_authid "
                "WHERE rolname='model_b_allocation_writer'") != "t"):
        raise RuntimeError("SCRAM preflight failed")
    addr = address(runner)
    rule = sql(f"""SELECT rule_number, auth_method FROM pg_hba_file_rules
        WHERE type='host' AND database=ARRAY['all'] AND user_name=ARRAY['all']
          AND CASE WHEN address='all' THEN true WHEN address LIKE '%.%'
              THEN ('{addr}'::inet & netmask::inet) = (address::inet & netmask::inet)
              ELSE false END ORDER BY rule_number LIMIT 1""")
    if not rule.endswith("|scram-sha-256"):
        raise RuntimeError("no matching SCRAM host rule")
    print("PASS PG18 SCRAM route", rule, flush=True)
    if profile:
        from model_b_transaction_fixture import committed_snapshot, hold_order, provision, snapshot
        provision(pg, runner, sql, runtime, commit=profile != "rollback", positive=positive)
        before = snapshot(sql)
    config = dict(host=address(pg), port=5432, database=DATABASE, password=writer, runtime_password=runtime,
                  release=f"{PROOF}/membership_writer", canary="JC381_BUILD_SENTINEL_4d0ecd6")

    def invoke(mode):
        result = subprocess.run(["docker", "exec", "-i", runner, "python3", "-I",
                                 f"{PROOF}/model_b_writer_boundary.py"], input=json.dumps(dict(config, profile=mode)),
                                text=True, capture_output=True, timeout=150)
        if any(value in result.stdout + result.stderr for value in (writer, admin, runtime)):
            raise RuntimeError("fixture output contained a credential")
        for _ in range(30):
            if sql("SELECT count(*) FROM pg_stat_activity WHERE usename='model_b_allocation_writer'") == "0":
                break
            time.sleep(.1)
        else:
            raise RuntimeError("writer database session remained")
        if mode in ("rollback", "deferred") and (sql("SELECT count(*) FROM public.order_line_items") != "0"
                         or snapshot(sql) != before):
            raise RuntimeError("rollback fixture data changed")
        return result

    if profile == "rollback":
        # A generic error, another SQLSTATE or failed cleanup cannot prove contention.
        with hold_order(pg, admin):
            if invoke(profile).returncode != 43:
                raise RuntimeError("expected MANIFEST_LOCK_TIMEOUT")
        print("PASS MANIFEST_LOCK_TIMEOUT 55P03 no mutation or writer session", flush=True)

    if profile == "commit" and not positive:
        # SHARE permits the reads but blocks the child INSERT inside Ash.
        with hold_order(pg, admin, block_child=True):
            blocked = invoke(profile)
            if blocked.returncode != 44 or blocked.stderr != "CHILD_LOCK_TIMEOUT_55P03\n":
                raise RuntimeError("expected CHILD_LOCK_TIMEOUT_55P03")
        if snapshot(sql) != before:
            raise RuntimeError("protected transaction timeout left partial data")
        print("PASS Ash child lock timeout 44 55P03 no mutation or writer session", flush=True)

    def verify(mode, *, expected=None):
        result = invoke(mode)
        if result.returncode == 43:
            raise RuntimeError("MANIFEST_LOCK_TIMEOUT")
        if result.returncode == 44:
            raise RuntimeError("WRITER_TRANSACTION_TIMEOUT")
        for line in result.stdout.splitlines():
            if line.startswith(("PASS ", "CHECK ")):
                print(line, flush=True)
        if result.returncode or "PASS all_fixture_uids_and_elevated_descendants_reaped" not in result.stdout:
            raise RuntimeError("protected fixture failed")
        print("PASS no writer database sessions")
        if mode == "rollback":
            if "PASS restricted_manifest_lock_recheck_tax_one_backend_rollback" not in result.stdout:
                raise RuntimeError("rollback proof missing")
            print("PASS rollback no residual lines or changes to fixture data")
        elif mode and f"PASS restricted_{expected or mode}_verified" not in result.stdout.splitlines():
            raise RuntimeError("protected transaction evidence missing")

    verify(profile)
    if profile == "deferred":
        print("PASS deferred tax 23514 at COMMIT after accepted_at, unchanged fixture")
    elif profile == "commit":
        accepted = committed_snapshot(sql, before, positive=positive)
        print("PASS independent COMMIT readback", "750bps tax=8" if positive else "0bps tax=0")
        verify("commit", expected="retry")
        if snapshot(sql) != accepted:
            raise RuntimeError("immutable retry changed fixture")
        print("PASS same-command retry immutable lookup only, unchanged fixture")
        verify("replay")
        if snapshot(sql) != accepted:
            raise RuntimeError("immutable replay changed fixture")
        print("PASS fresh read-only replay and target/mapping conflicts, unchanged fixture")


def main():
    if sys.argv[1:] not in ([], ["--rollback"], ["--commit"]):
        sys.exit("usage: model_b_writer_fixture.py [--rollback | --commit]")
    os.umask(0o077)
    with ExitStack() as stack:
        for image in (BUILDER, POSTGRES):
            docker("pull", "--platform", "linux/amd64", image, timeout=600)
        builder = build(stack)
        # Only the owner seed differs. Both commit cases install the same command.
        profiles = {(): [(None, False)], ("--rollback",): [("rollback", False)],
                    ("--commit",): [("rollback", False), ("deferred", False),
                                    ("commit", False), ("commit", True)]}
        for profile, positive in profiles[tuple(sys.argv[1:])]:
            with ExitStack() as fixture:
                network = docker("network", "create", "--internal", "jc381-" + secrets.token_hex(8))
                fixture.callback(docker, "network", "rm", network)
                runner = prepare_runner(fixture, network, builder)
                exercise(fixture, network, runner, profile=profile, positive=positive)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error) if isinstance(error, RuntimeError) else "writer fixture setup failed")
