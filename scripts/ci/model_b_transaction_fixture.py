"""Separate local JC-274 rollback profile. Only used with a fresh internal PG18 network."""

from contextlib import ExitStack, contextmanager
import json
from pathlib import Path
import secrets
import select
import subprocess

import model_b_role_security as roles
from model_b_allocation_lock_security import install_fixture_grants
from model_b_writer_fixture import BUILDER, PROOF, container, docker, transfer


def provision(pg, runner, sql, runtime):
    # Only the disposable migration container shares PG's loopback. The protected
    # runner never receives a migrator password or a migration script.
    migrator, direct = (secrets.token_urlsafe(40) for _ in range(2))
    sql(f"""
        ALTER ROLE model_b_migrator PASSWORD '{migrator}';
        CREATE ROLE model_b_direct_runtime LOGIN NOINHERIT PASSWORD '{direct}';
        CREATE ROLE model_b_pricing_maintainer LOGIN NOINHERIT;
        GRANT CONNECT ON DATABASE model_b_role_proof TO model_b_migrator,
          model_b_direct_runtime, model_b_pricing_maintainer;
    """)

    def owner(statement):
        return sql("SET ROLE model_b_owner;\n" + statement)

    with ExitStack() as stack:
        cid = container(stack, "--network", "container:" + pg, "--cap-drop", "ALL",
                        "--security-opt", "no-new-privileges", "--user", "65534:65534",
                        "--tmpfs", "/stage:rw,exec,nosuid,nodev,uid=65534,gid=65534,mode=0700",
                        "-w", "/stage", BUILDER, "sleep", "600")
        transfer(["docker", "exec", runner, "tar", "cf", "-", "-C", PROOF, "membership_writer"],
                 cid, "/stage")
        transfer(["tar", "cf", "-", "-C", "scripts/ci", "model_b_migrate.exs",
                  "model_b_contract_migrate.exs"], cid, "/stage")

        def migrate(stage):
            env = dict(PGHOST="127.0.0.1", PGPORT="5432", PGDATABASE="model_b_role_proof",
                       PGUSER=roles.MIGRATOR, PGPASSWORD=migrator, MODEL_B_MIGRATION_STAGE=stage,
                       GITHUB_ACTIONS="true", MODEL_B_CI_DISPOSABLE="true")
            script = "model_b_migrate.exs"
            if stage != "preflight":
                script = "model_b_contract_migrate.exs"
                env.update(MODEL_B_RUNTIME_USER=roles.RUNTIME, MODEL_B_RUNTIME_PASSWORD=runtime,
                           MODEL_B_DIRECT_RUNTIME_USER=roles.DIRECT_RUNTIME,
                           MODEL_B_DIRECT_RUNTIME_PASSWORD=direct)
            root = "/stage/membership_writer"
            version = root + "/releases/0.1.0"
            cmd = ["docker", "exec", "-i", cid, version + "/elixir", "--boot", version + "/start_clean",
                   "--boot-var", "RELEASE_LIB", root + "/lib", "--vm-args", version + "/vm.args",
                   "--eval", 'IO.read(:stdio, :line) |> Jason.decode!() |> System.put_env(); '
                   f'Code.require_file("{script}")']
            result = subprocess.run(cmd, input=json.dumps(env) + "\n", text=True,
                                    capture_output=True, timeout=300)
            # As in prepare_contract, the new checkout columns need their own
            # deployment grants after the initial preflight installs migrations.
            if stage == "checkout":
                if not result.returncode or "allocation runtime preflight failed: exact_legacy_column_grants" not in result.stdout:
                    raise RuntimeError("checkout grant prerequisite not established")
            elif result.returncode or "PASS " not in result.stdout:
                raise RuntimeError(f"isolated migration failed at {stage}")
            print("PASS isolated migration", stage, flush=True)

        def deploy(name):
            owner("\\set repo_role model_b_runtime\n\\set direct_repo_role model_b_direct_runtime\n" +
                  Path("scripts/deployment", name).read_text())

        migrate("preflight")
        install_fixture_grants(roles, owner)
        deploy("allocation_runtime_grants.sql")
        migrate("checkout")
        deploy("digital_checkout_runtime_grants.sql")
        migrate("contract")

    owner("""
        INSERT INTO public.orders(id,order_ref,currency_code,totals_finalized_at,
          shipping_country_code,tax_as_of,items_subtotal_minor,grand_total_minor,tax_total_minor)
          VALUES('01940000-0000-7000-8000-000000000001','JC274ROLLBACK','USD',now(),'US',
                 timestamp '2026-01-01 00:00:00.123400',100,100,0);
        INSERT INTO public.tax_rates(id,code,country_code,product_tax_category,rate_basis_points,
          active,shipping_taxable,precedence_rank,starts_at,ends_at,inserted_at,updated_at)
          VALUES('01940000-0000-7000-8000-000000000004','JC274ZERO','US','STANDARD',0,true,true,100,
                 timestamp '2026-01-01 00:00:00.123400',timestamp '2026-01-02 00:00:00.000001',now(),now());
        INSERT INTO public.membership_offer_revisions(id,offer_key,revision,currency)
          VALUES('01940000-0000-7000-8000-000000000002','JC274',1,'USD');
        INSERT INTO public.membership_offer_revision_components(id,revision_id,definition_key,
          gross_minor,discount_eligibility_key,tax_treatment_key)
          VALUES(public.uuid_generate_v7(),'01940000-0000-7000-8000-000000000002',
                 public.uuid_generate_v7(),100,'member','STANDARD');
        UPDATE public.membership_offer_revisions SET status='accepted',accepted_at=now(),
          fingerprint=public.membership_offer_revision_manifest_fingerprint(id)
          WHERE id='01940000-0000-7000-8000-000000000002';
    """)
    transfer(["tar", "cf", "-", "-C", str(Path("scripts/ci").resolve()), "model_b_transaction_probe.exs",
              "-C", str(Path("test/support").resolve()), "membership_transaction_proof.ex"],
             runner, PROOF + "/membership_writer")


def snapshot(sql):
    # Compare all data the writer could change, plus the Pricing and Order sources.
    tables = ("orders", "order_line_items", "order_adjustments", "order_line_component_allocation_sets",
              "order_line_component_allocations", "membership_offer_revisions",
              "membership_offer_revision_components", "tax_rates", "coupons", "promotions")
    return sql("SELECT jsonb_build_array(" + ",".join(
        f"(SELECT jsonb_agg(t ORDER BY id) FROM public.{name} t)" for name in tables) + ");")


@contextmanager
def hold_order(pg, admin):
    """Take a real row lock in a second session. Require a positive readiness signal."""
    command = ["docker", "exec", "-i", pg, "bash", "-ec",
               "IFS= read -r PGPASSWORD; export PGPASSWORD; "
               "exec psql -w -XqAt -v ON_ERROR_STOP=1 -U postgres -d model_b_role_proof"]
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, text=True) as holder:
        try:
            holder.stdin.write(admin + "\n" + """
                BEGIN;
                SET LOCAL ROLE model_b_owner;
                SET LOCAL idle_in_transaction_session_timeout = '120s';
                SELECT 'LOCKED' FROM public.orders
                WHERE id='01940000-0000-7000-8000-000000000001' FOR UPDATE;
            """)
            holder.stdin.flush()
            if not select.select([holder.stdout], [], [], 10)[0] or holder.stdout.readline().strip() != "LOCKED":
                raise RuntimeError("order lock not established")
            yield
        finally:
            try:
                holder.communicate("ROLLBACK;\n", timeout=5)
            except subprocess.TimeoutExpired:
                holder.kill()
                holder.wait()
                raise RuntimeError("lock holder cleanup failed") from None
            if holder.returncode:
                raise RuntimeError("lock holder failed")
