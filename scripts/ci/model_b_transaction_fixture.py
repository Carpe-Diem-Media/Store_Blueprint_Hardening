"""Isolated JC-274 transaction profiles. Only used with a fresh internal PG18 network."""

from contextlib import ExitStack, contextmanager
import json
from pathlib import Path
import secrets
import select
import subprocess

import model_b_role_security as roles
from model_b_allocation_lock_security import install_fixture_grants
from model_b_writer_fixture import BUILDER, PROOF, container, docker, transfer


def provision(pg, runner, sql, runtime, *, commit=False, positive=False):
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

    code, bps, tax = ("JC274POS", 750, 8) if positive else ("JC274ZERO", 0, 0)
    owner(f"""
        INSERT INTO public.orders(id,order_ref,currency_code,totals_finalized_at,
          shipping_country_code,tax_as_of,items_subtotal_minor,grand_total_minor,tax_total_minor)
          VALUES('01940000-0000-7000-8000-000000000001','JC274ROLLBACK','USD',now(),'US',
                 timestamp '2026-01-01 00:00:00.123400',100,{100 + tax},{tax});
        INSERT INTO public.tax_rates(id,code,country_code,product_tax_category,rate_basis_points,
          active,shipping_taxable,precedence_rank,starts_at,ends_at,inserted_at,updated_at)
          VALUES('01940000-0000-7000-8000-000000000004','{code}','US','STANDARD',{bps},true,true,100,
                 timestamp '2026-01-01 00:00:00.123400',timestamp '2026-01-02 00:00:00.000001',now(),now());
        INSERT INTO public.membership_offer_revisions(id,offer_key,revision,currency)
          VALUES('01940000-0000-7000-8000-000000000002','JC274',1,'USD');
        INSERT INTO public.membership_offer_revision_components(id,revision_id,definition_key,
          gross_minor,discount_eligibility_key,tax_treatment_key)
          VALUES('01940000-0000-7000-8000-000000000005','01940000-0000-7000-8000-000000000002',
                 '01940000-0000-7000-8000-000000000006',60,'member','STANDARD'),
                ('01940000-0000-7000-8000-000000000015','01940000-0000-7000-8000-000000000002',
                 '01940000-0000-7000-8000-000000000016',25,'member','STANDARD'),
                ('01940000-0000-7000-8000-000000000025','01940000-0000-7000-8000-000000000002',
                 '01940000-0000-7000-8000-000000000026',15,'member','STANDARD');
        UPDATE public.membership_offer_revisions SET status='accepted',accepted_at=now(),
          fingerprint=public.membership_offer_revision_manifest_fingerprint(id)
          WHERE id='01940000-0000-7000-8000-000000000002';
    """)
    transfer(["tar", "cf", "-", "-C", str(Path("scripts/ci").resolve()), "model_b_transaction_probe.exs",
              *(["model_b_commit_proof.exs", "-C", str(Path("rel/membership_writer").resolve()),
                 "membership_allocation_writer.exs", "membership_line_source.exs"] if commit else []),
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
def hold_order(pg, admin, *, block_child=False):
    """Block the manifest row lock or nested insert from a second session."""
    lock = ("LOCK TABLE public.order_line_component_allocations IN SHARE MODE; SELECT 'LOCKED';"
            if block_child else
            "SELECT 'LOCKED' FROM public.orders WHERE id='01940000-0000-7000-8000-000000000001' FOR UPDATE;")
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
            """ + lock + "\n")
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


def committed_snapshot(sql, before, *, positive):
    """Independent psql session. Only one line, one set and its three children may change."""
    after = snapshot(sql)
    original, current = json.loads(before), json.loads(after)
    children = current[4]
    for index, count in ((1, 1), (3, 1), (4, 3)):
        if original[index] is not None or len(current[index] or []) != count:
            raise RuntimeError("unexpected acceptance cardinality")
        current[index] = None
    if original != current:
        raise RuntimeError("unrelated fixture changes")
    # The first binary instance UUID receives the leftover unit after floors.
    prefix = "01940000-0000-7000-8000-0000000000"
    expected_rows = {
        prefix + "07": (prefix + "12", prefix + "05", prefix + "06", 60, 5 if positive else 0),
        prefix + "17": (prefix + "22", prefix + "15", prefix + "16", 25, 2 if positive else 0),
        prefix + "27": (prefix + "32", prefix + "25", prefix + "26", 15, 1 if positive else 0),
    }
    definitions = {row["id"]: row["definition_key"] for row in current[6]}
    actual = {}
    for row in children:
        if (row["allocation_set_id"] != prefix + "11" or row["order_line_item_id"] != prefix + "09"
                or row["evaluation_line_id"] != prefix + "08" or row["discount_minor"] != 0
                or row["net_minor"] != row["gross_minor"]):
            raise RuntimeError("independent grouped line binding failed")
        offer = row["offer_component_id"]
        actual[row["component_instance_id"]] = (row["id"], offer, definitions[offer],
                                                  row["gross_minor"], row["tax_minor"])
    if actual != expected_rows:
        raise RuntimeError("independent grouped child readback failed")
    expected = "JC274POS|750|8|108" if positive else "JC274ZERO|0|0|100"
    if sql("""
        SELECT r.code, r.rate_basis_points, l.tax_minor, o.grand_total_minor
        FROM public.order_line_component_allocation_sets s
        JOIN public.order_line_items l ON l.order_id=s.order_id
        JOIN public.orders o ON o.id=s.order_id AND o.id=l.order_id
        JOIN public.tax_rates r ON r.id=l.tax_rate_id_snapshot
        WHERE s.id='01940000-0000-7000-8000-000000000011'
          AND l.id='01940000-0000-7000-8000-000000000009'
          AND s.accepted_at IS NOT NULL AND s.source_adjustment_id IS NULL
          AND s.source_eligibility_key IS NULL AND s.source_rule_version IS NULL
          AND s.pricing_fingerprint ~ '^[0-9a-f]{64}$'
          AND s.pricing_fingerprint NOT IN (s.target_fingerprint,s.allocation_fingerprint)
          AND l.line_no=1 AND l.sku_snapshot='SKU' AND l.product_title_snapshot='Membership'
          AND l.unit_price_minor=100 AND l.tax_category_snapshot='STANDARD'
          AND l.quantity=1 AND l.currency='USD' AND l.line_total_minor=100
          AND l.net_line_total_minor=100 AND l.discount_allocated_minor=0
          AND o.items_subtotal_minor=100 AND o.tax_total_minor=l.tax_minor
          AND o.shipping_total_minor=0 AND o.shipping_tax_minor=0
          AND jsonb_array_length(s.tax_context->'lines')=1
          AND l.tax_rate_bps_snapshot=r.rate_basis_points AND l.tax_rate_code_snapshot=r.code
          AND s.tax_context->'tax_enabled'='true'::jsonb
          AND s.tax_context#>'{lines,0,rate_bps}'=to_jsonb(r.rate_basis_points)
          AND s.tax_context#>'{lines,0,tax_minor}'=to_jsonb(l.tax_minor)
          AND s.tax_context#>'{lines,0,net_minor}'=to_jsonb(l.net_line_total_minor)
          AND l.membership_occurrence_key_snapshot=s.occurrence_key
          AND l.membership_offer_revision_id_snapshot=s.offer_revision_id
          AND s.tax_context->'as_of'=to_jsonb(o.tax_as_of)
          AND s.tax_context#>'{lines,0,source}'=(to_jsonb(r)-'inserted_at'-'updated_at')
          AND s.tax_context#>>'{lines,0,line_id}'=l.id::text
    """) != expected:
        raise RuntimeError("independent acceptance readback failed")
    print("PASS grouped child bindings, gross 60/25/15, tax", "5/2/1" if positive else "0/0/0", flush=True)
    return after
