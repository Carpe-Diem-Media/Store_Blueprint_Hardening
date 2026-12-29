#!/usr/bin/env bash
# Disposable, offline linux/amd64 builder. See the fixture runbook for staging.
# docker.io/library/buildpack-deps@sha256:12b4d0a69e0002629fb1cafcbee44d46724901150c1c48730c80a7c3fc301032
set -euo pipefail
umask 077
cd /work
sha256sum -c <<'SUMS'
1956ad6584678b631ab4f9b8aebe2dac037cd7401abb44564a01134ff0ac5bed  otp_src_28.3.tar.gz
ca481510feb6dabc875bba43e44b25c7abafa53bd7a103639851b7aeace8a022  elixir-otp-28.zip
SUMS
tar xzf otp_src_28.3.tar.gz
unzip -q elixir-otp-28.zip -d /work/elixir
export ERL_FLAGS='+S 6:6'
(
  cd otp_src_28.3
  ./configure --prefix=/work/otp --with-ssl --with-ssl-rpath=no --disable-jit \
    --without-javac --without-wx --without-odbc
  make -j10
  make install
)
export PATH=/work/otp/bin:/work/elixir/bin:/usr/bin:/bin MIX_ENV=prod HEX_OFFLINE=1
cd /work/store
mix deps.compile
# Prove the ordinary Dockerfile command still assembles Store.
mix release
test -x _build/prod/rel/store/bin/store
test -z "$(find _build/prod/rel/store -name membership_allocation_writer.exs -o -name Elixir.Store.Orders.MembershipAllocationWriter.beam -o -name membership_line_source.exs -o -name Elixir.Store.Orders.MembershipLineSource.beam)"
test -f _build/prod/rel/store/releases/0.1.0/runtime.exs
# Inject a non-secret test marker only into the isolated writer build.
export DATABASE_URL=JC381_BUILD_SENTINEL_4d0ecd6
mix release membership_writer
cd _build/prod/rel/membership_writer
test -x releases/0.1.0/elixir
test -f releases/0.1.0/start_clean.boot
test ! -e releases/0.1.0/runtime.exs
cmp erts-16.2/bin/beam.smp /work/otp/lib/erlang/erts-16.2/bin/beam.smp
cmp lib/crypto-5.8/priv/lib/crypto.so /work/otp/lib/erlang/lib/crypto-5.8/priv/lib/crypto.so
sha256sum erts-16.2/bin/beam.smp lib/crypto-5.8/priv/lib/crypto.so
version_dir=$PWD/releases/0.1.0
env -i PATH=/usr/bin:/bin HOME=/nonexistent LANG=C.UTF-8 ERL_CRASH_DUMP=/dev/null \
  "$version_dir/elixir" --erl-config "$version_dir/sys" --boot "$version_dir/start_clean" \
  --boot-var RELEASE_LIB "$PWD/lib" --vm-args "$version_dir/vm.args" \
  --eval ':emu = :erlang.system_info(:emu_flavor)'
