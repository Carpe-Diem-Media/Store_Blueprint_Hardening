#!/usr/bin/env python3
"""Run the disposable Model B OS boundary proof as a trusted root provisioner.

Input is JSON on stdin. It contains the short-lived writer credential and must
never be printed. This fixture is restricted to an isolated CI runner/container.
"""

import hashlib
import json
import os
import pathlib
import pwd
import re
import secrets
import shutil
import signal
import socket
import stat
import subprocess
import sys
import time
import tempfile

ROOT = pathlib.Path('/opt/store-membership-writer')
NAMES = ('jc381_operator', 'jc381_writer', 'jc381_runtime')
UIDS = (25101, 25102, 25103)
LAUNCHER = pathlib.Path('/opt/jc381-writer-launch')
PROFILES = {name: pathlib.Path(f'/opt/jc274-{name}-launch')
            for name in ('rollback', 'commit', 'deferred', 'replay')}
SUDOERS = pathlib.Path('/etc/sudoers.d/jc381-writer-boundary')


def command(argv, **kwargs):
    return subprocess.run(argv, check=True, capture_output=True, timeout=30, **kwargs)


def denied(argv, env=None):
    result = subprocess.run(argv, env=env, capture_output=True, timeout=20, check=False)
    if result.returncode == 0:
        raise RuntimeError('negative permission check unexpectedly succeeded')


def as_user(user, *args):
    return ['runuser', '-u', user, '--', *args]


def audit_release(path, canary):
    if (path / 'releases/0.1.0/sys.config').read_bytes() != b'[].\n':
        raise RuntimeError('release configuration is not the required empty list')
    if list((path / 'releases').rglob('runtime.exs')):
        raise RuntimeError('runtime config was included')
    count = 0
    for root, directories, files in os.walk(path, followlinks=False):
        for name in directories + files:
            entry = pathlib.Path(root) / name
            if entry.is_symlink() or (entry.is_file() and entry.stat().st_nlink != 1):
                raise RuntimeError('release contains a symlink')
            if entry.is_file():
                count += 1
                if canary in entry.read_bytes():
                    raise RuntimeError('injected canary found in release')
    if count == 0:
        raise RuntimeError('empty release')
    print(f'PASS release_config_empty canary_absent files={count}', flush=True)


def native_manifest(release):
    # This fixture targets only the pinned Debian amd64 build. Include the
    # provider loaded by OpenSSL at runtime, which is absent from DT_NEEDED.
    system = pathlib.Path('/usr/lib/x86_64-linux-gnu')
    crypto = system / 'libcrypto.so.3'
    provider = system / 'ossl-modules/legacy.so'
    beam = release / 'erts-16.2/bin/beam.smp'
    nif = release / 'lib/crypto-5.8/priv/lib/crypto.so'
    required = {beam, nif, nif.with_name('crypto_callback.so'), crypto}
    for path, digest in (
        (crypto, '95b6c56e628dbd98abd9b4a3c1b1e9784352d9209a05d29eb31e11aeb20178ab'),
        (provider, '85fb605ab4d2a72683d7d80b65dc0073fde913f087218dac30bac9612b0e85a7'),
    ):
        if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
            raise RuntimeError('unexpected system crypto library')

    modules = set((release / 'lib').rglob('*.so'))
    helpers = {beam.with_name(n) for n in ('erlexec', 'erl_child_setup', 'inet_gethost')}
    helpers.update(pathlib.Path('/usr/bin') / n for n in
                   ('dash', 'dirname', 'basename', 'readlink', 'cut', 'sed', 'cat', 'env'))
    inputs = {beam, provider} | modules | helpers
    dynamic = command(['readelf', '-d', *sorted(inputs)]).stdout
    if b'RPATH' in dynamic or b'RUNPATH' in dynamic:
        raise RuntimeError('embedded native search path')
    deps = command(['ldd', *sorted(inputs)]).stdout
    if b'not found' in deps:
        raise RuntimeError('unresolved native dependency')
    resolved = {pathlib.Path(x).resolve(strict=True)
                for x in re.findall(r'(/[^ :\n]+) \(0x', deps.decode())}
    if crypto not in resolved or any(p.parent != system for p in resolved):
        raise RuntimeError('unexpected native resolution')
    dynamic = command(['readelf', '-d', *sorted(resolved)]).stdout
    if b'RPATH' in dynamic or b'RUNPATH' in dynamic:
        raise RuntimeError('system dependency search path')
    for path in inputs | resolved:
        for parent in (path, *path.parents):
            st = parent.lstat()
            if st.st_uid != 0 or st.st_mode & 0o022 or stat.S_ISLNK(st.st_mode):
                raise RuntimeError('untrusted native path')
    allowed = {beam, provider} | modules | resolved
    if not required <= allowed:
        raise RuntimeError('incomplete native closure')
    print(f'PASS native_closure bundled_modules={len(modules)} system={len(resolved)}', flush=True)
    return {'allowed': sorted(map(str, allowed)), 'required': sorted(map(str, required))}


def secure_install(path, config):
    writer = pwd.getpwnam('jc381_writer')
    current = ROOT.parent
    while True:
        info = current.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise RuntimeError('unsafe installation ancestor')
        if current == current.parent:
            break
        current = current.parent
    ROOT.mkdir(mode=0o700)
    os.chmod(ROOT, 0o700)
    destination = ROOT / 'release'
    shutil.copytree(path, destination, symlinks=True)
    for root, directories, files in os.walk(destination, followlinks=False):
        os.chown(root, 0, writer.pw_gid)
        os.chmod(root, 0o750)
        for name in files:
            file = pathlib.Path(root) / name
            mode = file.stat().st_mode
            os.chown(file, 0, writer.pw_gid)
            os.chmod(file, 0o750 if mode & 0o111 else 0o640)
    manifest = native_manifest(destination)
    with (ROOT / 'native.json').open('x') as stream:
        json.dump(manifest, stream)
    credential = ROOT / 'credentials.json'
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC | os.O_NOFOLLOW
    previous_umask = os.umask(0o022)
    try:
        fd = os.open(credential, flags, 0o600)
    finally:
        os.umask(previous_umask)
    try:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_gid != 0
                or stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1
                or (credential.lstat().st_dev, credential.lstat().st_ino) != (info.st_dev, info.st_ino)):
            raise RuntimeError('unsafe credential creation')
        for user in ('jc381_runtime', 'jc381_operator'):
            denied(as_user(user, 'cat', str(credential)))
        data = json.dumps(config).encode()
        view = memoryview(data)
        while view:
            written = os.write(fd, view)
            if written <= 0:
                raise RuntimeError('credential write failed')
            view = view[written:]
        if os.fstat(fd).st_size != len(data):
            raise RuntimeError('incomplete credential write')
        os.fchown(fd, 0, writer.pw_gid)
        os.fchmod(fd, 0o640)
        info = os.fstat(fd)
        if info.st_uid != 0 or info.st_gid != writer.pw_gid or stat.S_IMODE(info.st_mode) != 0o640:
            raise RuntimeError('unsafe credential ownership')
    finally:
        os.close(fd)
    with LAUNCHER.open('xb') as stream:
        stream.write(pathlib.Path(__file__).with_name('model_b_writer_launcher.py').read_bytes())
    os.chown(LAUNCHER, 0, 0)
    os.chmod(LAUNCHER, 0o755)
    with SUDOERS.open('x', encoding='ascii') as stream:
        stream.write('jc381_operator ALL=(root) NOPASSWD: NOSETENV: /opt/jc381-writer-launch ""\n')
    os.chmod(SUDOERS, 0o440)
    command(['visudo', '-cf', str(SUDOERS)])
    os.chown(ROOT, 0, writer.pw_gid)
    os.chmod(ROOT, 0o750)
    try:
        unexpected = os.open(credential, flags, 0o600)
    except FileExistsError:
        pass
    else:
        os.close(unexpected)
        raise RuntimeError('credential reuse unexpectedly allowed')
    command(as_user('jc381_writer', 'python3', '-I', '-c',
                    'import sys; open(sys.argv[1], "rb").read(1)', str(credential)))
    print('PASS private_creation_0600 published_0640 actual_writer_open', flush=True)
    for user in ('jc381_runtime', 'jc381_operator'):
        denied(as_user(user, 'cat', str(credential)))


def ordinary_probe_denial(store, host, runtime_password):
    # Boot the ordinary Store code without any credential or privileged launcher.
    with tempfile.TemporaryDirectory(dir='/opt') as parent:
        release = pathlib.Path(parent) / 'store'
        shutil.copytree(store, release, ignore=shutil.ignore_patterns('COOKIE'))
        command(['chmod', '-R', 'a+rX,go-w', str(release)])
        os.chmod(parent, 0o711)
        version = release / 'releases/0.1.0'
        expression = """
        true = Code.ensure_loaded?(Store.Release)
        false = Code.ensure_loaded?(Store.Orders.MembershipAllocationWriter)
        false = Code.ensure_loaded?(Store.Orders.MembershipLineSource)
        true = function_exported?(Store.Release, :membership_writer_boundary_probe, 0)
        {:error, :eacces} = File.read("/opt/store-membership-writer/credentials.json")
        IO.puts("RUNTIME_ACCESS_DENIED")
        Store.Release.membership_writer_boundary_probe()
        """
        vm = as_user('jc381_runtime', '/usr/bin/env', '-i', 'PATH=/usr/bin:/bin',
                     'LANG=C.UTF-8', 'HOME=/nonexistent', 'ERL_CRASH_DUMP=/dev/null',
                     str(version / 'elixir'), '--boot', str(version / 'start_clean'),
                     '--boot-var', 'RELEASE_LIB', str(release / 'lib'), '--eval')
        result = subprocess.run([*vm, expression], stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=15, cwd='/')
        if result.returncode != 1 or result.stdout.strip() != b'RUNTIME_ACCESS_DENIED':
            raise RuntimeError('ordinary exported probe denial not established')
        # A second VM receives only its own ordinary fixture password over stdin.
        # Establish that the password works before trying other roles on that route.
        cross_login = """
        Process.flag(:trap_exit, true)
        {:ok, _} = Application.ensure_all_started(:postgrex)
        :ok = :logger.set_primary_config(:level, :none)
        [host, password] = Jason.decode!(IO.read(:stdio, :eof))
        opts = [hostname: host, port: 5432, database: "model_b_role_proof",
                password: password, connect_timeout: 5000, timeout: 5000,
                parameters: [default_transaction_read_only: "on"]]
        {:ok, conn} = Postgrex.start_link([username: "model_b_runtime", backoff_type: :stop] ++ opts)
        {:ok, %{rows: [["model_b_runtime", "model_b_runtime"]]}} =
          Postgrex.query(conn, "SELECT current_user, session_user", [])
        GenServer.stop(conn)
        for role <- ["model_b_allocation_writer", "model_b_migrator", "postgres"] do
          {:error, %Postgrex.Error{postgres: %{pg_code: "28P01"}}} =
            Postgrex.SimpleConnection.start_link(Store.Orders.MembershipWriterBoundary,
              self(), [username: role, sync_connect: true, auto_reconnect: false] ++ opts)
        end
        # Match the protected transaction settings with only the ordinary login.
        # Neither Ash context nor skipping policy evaluation may substitute for it.
        alias Store.Orders.{Facade, MembershipOccurrence, MembershipWriterBoundary,
                            OrderLineComponentAllocationSet}
        alias Store.Repo
        for app <- [:ecto_sql, :ash], do: ({:ok, _} = Application.ensure_all_started(app))
        {:ok, pool} = Repo.start_link(Keyword.merge(opts, username: "model_b_runtime",
          name: nil, pool_size: 1, log: false,
          parameters: [default_transaction_read_only: "on", transaction_timeout: "10s"]))
        previous = Repo.put_dynamic_repo(pool)
        try do
          {:error, :denied} = Repo.transaction(fn ->
            Repo.query!("SET TRANSACTION ISOLATION LEVEL READ COMMITTED, READ WRITE")
            Repo.query!("SET LOCAL lock_timeout='1s'")
            Repo.query!("SET LOCAL statement_timeout='5s'")
            Repo.query!("SET LOCAL idle_in_transaction_session_timeout='5s'")
            %{rows: [["model_b_runtime", "model_b_runtime"]]} =
              Repo.query!("SELECT current_user, session_user")
            :denied = MembershipWriterBoundary.transaction_identity()
            id = "01940000-0000-7000-8000-000000000001"
            p = %MembershipOccurrence{order_id: id, occurrence_key: id, offer_revision_id: id,
              offer_fingerprint: String.duplicate("a", 64), target_fingerprint: String.duplicate("b", 64),
              allocation_rule_version: "v1",
              mappings: [%MembershipOccurrence.Mapping{offer_component_id: id,
                component_instance_id: id, evaluation_line_id: id, order_line_item_id: id}]}
            :ok = MembershipOccurrence.validate(p)
            {:error, %Ash.Error.Forbidden{}} = Facade.accept_complete_for_system([p])
            for authorize <- [true, false] do
              actor = %{system?: true}
              input = Ash.ActionInput.for_action(OrderLineComponentAllocationSet,
                :accept_complete, %{occurrences: [p]}, domain: Store.Orders,
                actor: actor, context: %{system?: true})
              true = input.valid?
              {:error, %Ash.Error.Forbidden{}} = Ash.run_action(input,
                domain: Store.Orders, actor: actor, authorize?: authorize)
            end
            %{rows: [[0]]} = Repo.query!("SELECT coalesce(sum(n_tup_ins+n_tup_upd+n_tup_del),0)::bigint FROM pg_stat_xact_user_tables")
            Repo.rollback(:denied)
          end)
        after
          Repo.put_dynamic_repo(previous)
          Supervisor.stop(pool)
        end
        IO.puts("CROSS_LOGIN_DENIED")
        """
        result = subprocess.run([*vm, cross_login], cwd='/', timeout=30, capture_output=True,
                                input=json.dumps([host, runtime_password]).encode())
        if result.returncode or result.stdout.strip() != b'CROSS_LOGIN_DENIED':
            raise RuntimeError('ordinary credential cross-login denial failed')
    print('PASS runtime_accept_complete_denied facade forged_actor bypass no_dml', flush=True)
    print('PASS runtime_login writer_migrator_admin_denied_28P01', flush=True)
    print('PASS ordinary_vm exported_probe_denied credential_eacces', flush=True)


def sudo_denied(user, *args):
    # Preserve forged values until sudo sees them. Never count a launcher
    # error, missing executable or unknown account as a policy denial.
    invocation = as_user(user, 'env', 'LC_ALL=C', 'SUDO_USER=jc381_operator',
                         f'SUDO_UID={UIDS[0]}', 'USER=jc381_operator', 'ACTOR=operator',
                         'sudo', '-n', *args)
    result = subprocess.run(invocation, capture_output=True, timeout=10)
    reasons = (b'a password is required', b'not allowed to execute', b'not in the sudoers')
    if result.returncode != 1 or result.stdout or not any(x in result.stderr for x in reasons):
        raise RuntimeError('expected sudo policy refusal')


def permission_checks():
    for user in ('jc381_operator', 'jc381_runtime'):
        for path in (ROOT / 'credentials.json', ROOT / 'release/releases/COOKIE',
                     ROOT / 'release/releases/0.1.0/sys.config'):
            denied(as_user(user, 'test', '-r', str(path)))
        for path in (LAUNCHER, ROOT / 'release/releases/0.1.0/elixir', ROOT):
            denied(as_user(user, 'test', '-w', str(path)))
    denied(as_user('jc381_writer', 'test', '-w', str(ROOT / 'release/releases/0.1.0/elixir')))
    denied(as_user('jc381_runtime', str(LAUNCHER)))
    denied(as_user('jc381_operator', str(LAUNCHER)))
    sudo_denied('jc381_runtime', str(LAUNCHER))
    sudo_denied('jc381_runtime', '-u', 'jc381_writer', '/usr/bin/id')
    sudo_denied('jc381_runtime', '-u', 'jc381_operator', '/usr/bin/id')
    sudo_denied('jc381_operator', str(LAUNCHER), 'extra')
    print('PASS uid_permissions sudo_impersonation arguments forged_environment', flush=True)


def verify_quiescent():
    # The dedicated runner has only Docker init, its sleep child and this
    # provisioner. Count exited-but-unreaped processes too, regardless of UID.
    deadline = time.monotonic() + 3
    while True:
        remaining = []
        for proc in pathlib.Path('/proc').iterdir():
            if not proc.name.isdigit() or int(proc.name) in (1, os.getpid()):
                continue
            try:
                status = (proc / 'status').read_text(encoding='ascii')
            except FileNotFoundError:
                continue
            fields = dict(line.split(':', 1) for line in status.splitlines() if ':' in line)
            remaining.append((fields['Name'].strip(), fields['PPid'].strip(),
                              fields['Uid'].split()[0], fields['State'].split()[0]))
        if remaining == [('sleep', '1', '0', 'S')]:
            return
        if time.monotonic() >= deadline:
            raise RuntimeError('fixture process cleanup failed')
        time.sleep(0.05)


def failure_and_cleanup():
    credential = ROOT / 'credentials.json'
    original = credential.read_bytes()
    try:
        for label, password, expected in [('wrong', secrets.token_urlsafe(32), 41),
                                          ('empty', '', 41), ('missing', None, 42)]:
            invalid = json.loads(original)
            if password is None:
                del invalid['password']
            else:
                invalid['password'] = password
            with credential.open('r+b') as stream:
                stream.write(json.dumps(invalid).encode())
                stream.truncate()
            result = subprocess.run(as_user('jc381_operator', 'sudo', '-n', str(LAUNCHER)),
                                    capture_output=True, timeout=25)
            if result.returncode != expected or result.stdout:
                raise RuntimeError(f'{label} authentication control failed')
            print('PASS', label, '28P01' if expected == 41 else 'local_denial', flush=True)
            verify_quiescent()
    finally:
        with credential.open('r+b') as stream:
            stream.write(original)
            stream.truncate()

    release = ROOT / 'release'
    print('CHECK unsafe_ancestor', flush=True)
    os.chmod(release, 0o770)
    try:
        denied(as_user('jc381_operator', 'sudo', '-n', str(LAUNCHER)))
    finally:
        os.chmod(release, 0o750)
    print('CHECK symlink', flush=True)
    target = release / 'forbidden-link'
    target.symlink_to('/tmp')
    try:
        denied(as_user('jc381_operator', 'sudo', '-n', str(LAUNCHER)))
    finally:
        target.unlink()
    verify_quiescent()
    linked = release / 'forbidden-hardlink'
    linked.hardlink_to(release / 'releases/0.1.0/elixir')
    try:
        denied(as_user('jc381_operator', 'sudo', '-n', str(LAUNCHER)))
    finally:
        linked.unlink()
    verify_quiescent()
    print('PASS authentication_failure unsafe_ancestor symlink_hardlink_denials cleanup', flush=True)


def timeout_and_detached_cleanup():
    # Root-only test copy uses the identical supervisor with a bounded test
    # expression that forks a detached writer child. No probe input is changed.
    with tempfile.TemporaryDirectory(dir='/opt') as directory:
        os.chown(directory, UIDS[1], -1)
        check_detached_child(pathlib.Path(directory) / 'detached.pid')


def check_detached_child(marker):
    child_code = ("import os,time\n"
                  "if os.fork()==0:\n"
                  " os.setsid()\n"
                  f" open({str(marker)!r},'x').write(str(os.getpid()))\n"
                  " time.sleep(60)\n"
                  "else: time.sleep(60)\n")
    expression = 'System.cmd("/usr/bin/python3", ["-c", ' + json.dumps(child_code) + '])'
    source = LAUNCHER.read_text(encoding='utf-8')
    source = source.replace('EXPR = "Store.Release.membership_writer_boundary_probe()"',
                            'EXPR = ' + repr(expression), 1)
    source = source.replace('communicate(timeout=15)', 'communicate(timeout=2)', 1)
    test_launcher = ROOT / 'test-timeout-launch'
    with test_launcher.open('x', encoding='utf-8') as stream:
        stream.write(source)
    os.chmod(test_launcher, 0o700)
    try:
        denied([str(test_launcher)], env=dict(os.environ, SUDO_UID=str(UIDS[0]), SUDO_USER='jc381_operator'))
        if not marker.exists():
            raise RuntimeError('detached child was not observed')
        pid = int(marker.read_text())
        if pathlib.Path('/proc', str(pid)).exists():
            raise RuntimeError('detached writer child survived timeout')
        verify_quiescent()
    finally:
        test_launcher.unlink(missing_ok=True)
        marker.unlink(missing_ok=True)
    print('PASS timeout detached_writer_child_reaped', flush=True)


def positive_and_inspection(config, launcher=LAUNCHER, marker=b'WRITER_IDENTITY_VERIFIED'):
    invocation = as_user('jc381_operator', 'sudo', '-n', str(launcher))
    process = subprocess.Popen(invocation, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    beam = None
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline and process.poll() is None:
        for entry in pathlib.Path('/proc').iterdir():
            if not entry.name.isdigit():
                continue
            try:
                status = (entry / 'status').read_text(encoding='ascii')
                uid = next(line for line in status.splitlines() if line.startswith('Uid:')).split()[1]
                comm = (entry / 'comm').read_text().strip()
                if uid == str(UIDS[1]) and comm == 'beam.smp':
                    beam = int(entry.name)
                    os.kill(beam, signal.SIGSTOP)
                    break
            except (OSError, StopIteration, ProcessLookupError):
                continue
        if beam:
            break
        time.sleep(0.002)
    if beam is None:
        process.kill()
        process.communicate()
        raise RuntimeError('writer process inspection was not observed')
    try:
        proc = f'/proc/{beam}'
        fields = dict(line.split(':', 1) for line in status.splitlines() if ':' in line)
        writer = pwd.getpwnam('jc381_writer')
        if (set(fields['Uid'].split()) != {str(writer.pw_uid)} or
                set(fields['Gid'].split()) != {str(writer.pw_gid)} or fields['Groups'].strip()
                or int(fields['CapEff'], 16)):
            raise RuntimeError('writer identity mismatch')
        denied(as_user('jc381_runtime', 'cat', proc + '/environ'))
        denied(as_user('jc381_runtime', 'kill', '-0', str(beam)))
        denied(as_user('jc381_runtime', 'kill', '-CONT', str(beam)))
        argv = pathlib.Path(proc, 'cmdline').read_bytes()
        cookie = (ROOT / 'release/releases/COOKIE').read_bytes().strip()
        secret = config['password'].encode()
        if cookie in argv or secret in argv or b'--cookie' in argv or b'-setcookie' in argv:
            raise RuntimeError('secret or cookie option exposed in argv')
    finally:
        os.kill(beam, signal.SIGCONT)
    out, err = process.communicate(timeout=30)
    if secret in out + err or cookie in out + err:
        raise RuntimeError('sensitive output')
    if launcher in PROFILES.values() and process.returncode in (43, 44):
        verify_quiescent()
        if process.returncode == 43 and not out and err.strip() == b'MANIFEST_LOCK_TIMEOUT':
            sys.exit(43)
        if process.returncode == 44 and not out and err == b'CHILD_LOCK_TIMEOUT_55P03\n':
            print('CHILD_LOCK_TIMEOUT_55P03', file=sys.stderr)
            sys.exit(44)
        if process.returncode == 44 and not out and not err:
            sys.exit(44)
        raise RuntimeError('unexpected timeout diagnostic')
    if launcher == PROFILES['commit'] and out.strip() == b'WRITER_RETRY_VERIFIED':
        marker = b'WRITER_RETRY_VERIFIED'
    if process.returncode != 0 or out.strip() != marker:
        raise RuntimeError('authorized writer attestation failed')
    print(f'PASS actual_writer_uid={UIDS[1]} runtime_uid={UIDS[2]} argv_redacted environment_denied', flush=True)
    print('PASS authorized_operator restricted_database_identity no_listeners', flush=True)
    return marker


def protected_transaction(config, profile):
    launcher = PROFILES[profile]
    # Same audited supervisor, different fixed path and output contract. Only
    # installed after the identity proof and its negative controls pass.
    with launcher.open('xb') as stream:
        stream.write(LAUNCHER.read_bytes())
    os.chmod(launcher, 0o755)
    with SUDOERS.open('a', encoding='ascii') as stream:
        stream.write(f'jc381_operator ALL=(root) NOPASSWD: NOSETENV: {launcher} ""\n')
    command(['visudo', '-cf', str(SUDOERS)])
    for user in ('jc381_operator', 'jc381_runtime'):
        denied(as_user(user, str(launcher)))
        denied(as_user(user, 'test', '-w', str(launcher)))
        denied(as_user(user, 'test', '-r', str(ROOT / 'release/model_b_transaction_probe.exs')))
        denied(as_user(user, 'test', '-r', str(ROOT / 'release/membership_allocation_writer.exs')))
        denied(as_user(user, 'test', '-r', str(ROOT / 'release/membership_line_source.exs')))
    sudo_denied('jc381_runtime', str(launcher))
    sudo_denied('jc381_operator', str(launcher), 'extra')
    outcome = positive_and_inspection(config, launcher, f'WRITER_{profile.upper()}_VERIFIED'.encode())
    verify_quiescent()
    if outcome == b'WRITER_RETRY_VERIFIED':
        print('PASS restricted_retry_verified', flush=True)
    elif profile == 'rollback':
        print('PASS restricted_manifest_lock_recheck_tax_one_backend_rollback', flush=True)
    else:
        print(f'PASS restricted_{profile}_verified', flush=True)


def main():
    if os.geteuid() != 0 or not pathlib.Path('/.dockerenv').exists():
        raise RuntimeError('fixture requires disposable CI/container root')
    cfg = json.load(sys.stdin)
    if (cfg['database'] != 'model_b_role_proof' or cfg['port'] != 5432 or
            cfg['host'] != socket.gethostbyname('jc381-scram-proof')):
        raise RuntimeError('unexpected database target')
    source = pathlib.Path(cfg.pop('release')).resolve(strict=True)
    canary = cfg.pop('canary').encode()
    runtime_password = cfg.pop('runtime_password')
    profile = cfg.pop('profile', None)
    if profile is not None and profile not in PROFILES:
        raise RuntimeError('unknown protected profile')
    audit_release(source, canary)
    if any(os.path.lexists(p) for p in (ROOT, SUDOERS, LAUNCHER, *PROFILES.values())):
        raise RuntimeError('fixture destination already exists')
    verify_quiescent()
    created = []
    try:
        for name, uid in zip(NAMES, UIDS):
            try:
                pwd.getpwnam(name)
                raise RuntimeError('fixture OS user already exists')
            except KeyError:
                pass
            command(['useradd', '--no-create-home', '--uid', str(uid), '--user-group', name])
            created.append(name)
        secure_install(source, cfg)
        permission_checks()
        ordinary_probe_denial(source.parent / 'store', cfg['host'], runtime_password)
        verify_quiescent()
        positive_and_inspection(cfg)
        verify_quiescent()
        failure_and_cleanup()
        timeout_and_detached_cleanup()
        verify_quiescent()
        if profile is not None:
            protected_transaction(cfg, profile)
        print('PASS all_fixture_uids_and_elevated_descendants_reaped', flush=True)
    finally:
        SUDOERS.unlink(missing_ok=True)
        if profile is not None:
            PROFILES[profile].unlink(missing_ok=True)
        LAUNCHER.unlink(missing_ok=True)
        if ROOT.exists():
            shutil.rmtree(ROOT)
        for name in reversed(created):
            command(['userdel', name])


if __name__ == '__main__':
    try:
        main()
    except RuntimeError as error:
        print(f'FAIL writer boundary fixture: {error}', file=sys.stderr)
        sys.exit(1)
    except (OSError, KeyError, ValueError, subprocess.SubprocessError):
        print('FAIL writer boundary fixture: fixture operation failed', file=sys.stderr)
        sys.exit(1)
