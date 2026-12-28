#!/usr/bin/env bash
# This test owns a disposable GitHub-hosted VM including its Docker daemon.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" = true && "${RUNNER_ENVIRONMENT:-}" = github-hosted ]]
[[ -z "$(docker ps -aq --filter label=com.docker.compose.project=eirinchan)" ]]
[[ -z "$(docker volume ls -q --filter label=com.docker.compose.project=eirinchan)" ]]
export BUILDKIT_PROGRESS=plain
work=$(mktemp -d)
project="$work/site"
mkdir "$project"
if [[ "$1" == upgrade || "$1" == stable ]]; then
  git -C previous archive HEAD | tar -xf - -C "$project"
  # 2.4.5 used mix run, which reads production secrets during docker build.
  # Change only this build invocation. Keep its app, migrations and installer intact.
  sed -i 's|RUN mix run --no-start priv/scripts/|RUN elixir -pa _build/prod/lib/jason/ebin priv/scripts/|' "$project/Dockerfile"
else
  git archive HEAD | tar -xf - -C "$project"
fi
cd "$project"

# Answer prompts as they arrive. Compose also reads stdin during installation.
echo "::group::Install $1"
/usr/bin/python3 - <<'PY'
import pexpect, secrets, sys
child = pexpect.spawn("./eirinchan", ["install"], echo=False, encoding="utf-8", timeout=1200)
child.logfile_read = sys.stdout
password = secrets.token_hex(24)
for prompt, answer in [("Public hostname", "board.example.invalid"), ("[y/N]", "n"),
                       ("Administrator username:", "tester"), ("Administrator password", password),
                       ("Confirm administrator password:", password)]:
    child.expect_exact(prompt)
    child.sendline(answer)
child.expect(pexpect.EOF)
child.close()
assert child.exitstatus == 0
PY
echo "::endgroup::"

compose() {
  docker compose --env-file .eirinchan/install.env "$@"
}
sql() {
  compose exec -T database psql -XAtq -v ON_ERROR_STOP=1 -U eirinchan -d eirinchan -c "$1"
}
app() {
  compose exec -T --user eirinchan app sh -ec "cd /var/lib/eirinchan && $1"
}
verify() {
  ./eirinchan doctor
  [[ "$(sql 'select value from lifecycle_probe')" == original ]]
  app 'test "$(cat tmp/build/upload.fixture)" = example && test -s var/settings.json'
  app 'sha256sum var/settings.json' | cmp - "$work/settings.hash"
  sha256sum --check --status "$work/secrets.hash"
  [[ "$(sql "select count(*) from mod_users where username='tester' and role='admin'")" = 1 ]]
}
sql "create table lifecycle_probe (value text); insert into lifecycle_probe values ('original')"
app 'echo example >tmp/build/upload.fixture; if ! test -s var/settings.json; then echo "{}" >var/settings.json; fi'
app 'sha256sum var/settings.json' >"$work/settings.hash"
sha256sum .eirinchan/secrets/* >"$work/secrets.hash"

if [[ "$1" == upgrade || "$1" == stable ]]; then
  before=$(sql 'select count(*) from schema_migrations')
  mv "$project" "$work/old"
  mkdir "$project"
  git -C "$GITHUB_WORKSPACE" archive HEAD | tar -xf - -C "$project"
  mv "$work/old/.eirinchan" "$project/"
  cd "$project"
  if [[ "$1" == stable ]]; then
    [[ "$STABLE_TAG" == "v$(cat "$work/old/VERSION")" ]]
    ./eirinchan update "$STABLE_TAG"
    grep -Eq '^EIRINCHAN_IMAGE=ghcr.io/eltanschauung/eirinchan@sha256:[0-9a-f]{64}$' .eirinchan/install.env
    verify
  fi
  ./eirinchan update --build
  after=$(sql 'select count(*) from schema_migrations')
  [[ "$after" -gt "$before" || ( "$1" == stable && "$after" -eq "$before" ) ]]
  verify
  # Make the next candidate fail after the dump has been loaded into new volumes.
  cp .eirinchan/install.env "$work/working.env"
  printf '\nRUN printf "#!/bin/sh\\nexit 42\\n" > /app/bin/container-migrate\n' >> Dockerfile
  if ./eirinchan update --build; then exit 1; fi
  cmp .eirinchan/install.env "$work/working.env"
  verify
else
  ./eirinchan backup "$work/snapshot"
  [[ "$(stat -c %a "$work/snapshot")" = 700 ]]
  sql "update lifecycle_probe set value='changed'"
  app 'rm tmp/build/upload.fixture'
  if ./eirinchan restore "$work/snapshot"; then exit 1; fi
  ./eirinchan restore "$work/snapshot" --replace
  verify
  ./eirinchan stop
  mv .eirinchan "$work/saved"
  ./eirinchan restore "$work/snapshot"
  verify
  echo corrupted >>"$work/snapshot/database.dump"
  if ./eirinchan restore "$work/snapshot" --replace; then exit 1; fi
  verify
fi
