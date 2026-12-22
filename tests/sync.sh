# sync/sync.sh のテスト。tests/run.sh から source し、assert_exit_code と集計を共有する。
# 一時ディレクトリに同期先の git リポジトリを作り、ネットワークを使わずに確かめる。

SYNC_TMP="$(mktemp -d)"
trap 'rm -rf "$SYNC_TMP"' EXIT

# 利用者の git 設定（hooksPath・autocrlf など）に左右されないようにする
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
# gh actions-lock の代わりに何もしないコマンドを使う
export SYNC_LOCK_CMD=true

git init -q -b main "$SYNC_TMP/pinned-skill-gate"
printf '* text=auto eol=lf\n' > "$SYNC_TMP/pinned-skill-gate/.gitattributes"
git -C "$SYNC_TMP/pinned-skill-gate" add .gitattributes
git -C "$SYNC_TMP/pinned-skill-gate" commit -q -m init
git init -q -b main "$SYNC_TMP/jp-law-skill"

SYNC=(bash sync/sync.sh --src-dir "$SYNC_TMP")

# dry-run は除外指定のファイルを出さず、verify-lockfile.yml を出す
sync_dry_run_skips_excluded() {
  local out
  out="$("${SYNC[@]}" --dry-run pinned-skill-gate 2>&1)" || return 1
  [[ "$out" == *verify-lockfile.yml* ]] || { echo "verify-lockfile.yml が出力に無い" >&2; return 1; }
  [[ "$out" != *"/.gitattributes"* ]] || { echo ".gitattributes の差分が出力にある" >&2; return 1; }
}

commit_count() { git -C "$SYNC_TMP/$1" rev-list --count "$2"; }

# --no-push は新しいブランチに同期の commit を 1 つ作る
sync_no_push_commits_once() {
  "${SYNC[@]}" --no-push --branch t jp-law-skill > /dev/null || return 1
  [ "$(commit_count jp-law-skill t)" -eq 1 ]
}

# 2 回目は差分が無いため commit を作らない
sync_no_push_is_idempotent() {
  "${SYNC[@]}" --no-push --branch t jp-law-skill > /dev/null || return 1
  [ "$(commit_count jp-law-skill t)" -eq 1 ]
}

# 既存のブランチに同期すると、その commit を残したまま 1 つ増える
sync_no_push_keeps_existing_branch() {
  local repo="$SYNC_TMP/pinned-skill-gate"
  git -C "$repo" checkout -q -b t2
  git -C "$repo" commit -q --allow-empty -m existing-work
  git -C "$repo" checkout -q main
  "${SYNC[@]}" --no-push --branch t2 pinned-skill-gate > /dev/null || return 1
  [ "$(commit_count pinned-skill-gate t2)" -eq 3 ] || return 1
  [[ "$(git -C "$repo" log t2 --format=%s)" == *existing-work* ]] || return 1
  # 除外指定の .gitattributes は書き換えない
  [ "$(git -C "$repo" show t2:.gitattributes)" = '* text=auto eol=lf' ]
}

assert_exit_code 0 "sync: dry-run は除外ファイルを出さず verify-lockfile.yml を出す" sync_dry_run_skips_excluded
assert_exit_code 0 "sync: --no-push は新しいブランチに 1 commit を作る" sync_no_push_commits_once
assert_exit_code 0 "sync: 2 回目の --no-push は commit を増やさない" sync_no_push_is_idempotent
assert_exit_code 0 "sync: 既存ブランチの commit を残して同期する" sync_no_push_keeps_existing_branch

# 改行コードだけが違うファイルは差分として扱わない（Windows の autocrlf 環境）
sync_dry_run_ignores_crlf() {
  local repo="$SYNC_TMP/crlf-only" out p
  mkdir -p "$repo"
  git init -q -b main "$repo"
  for p in .gitattributes .markdownlint.json .github/dependabot.yml .github/workflows/verify-lockfile.yml; do
    mkdir -p "$repo/$(dirname "$p")"
    tr -d '\r' < "sync/files/$p" | sed 's/$/\r/' > "$repo/$p"
  done
  out="$("${SYNC[@]}" --dry-run crlf-only 2>&1)" || return 1
  [[ "$out" == *"[同期済み]"* ]] || { echo "$out" >&2; return 1; }
}
assert_exit_code 0 "sync: dry-run は改行コードだけの違いを差分にしない" sync_dry_run_ignores_crlf

# push する同期で、origin のブランチにだけある commit を消さない
sync_push_keeps_remote_commits() {
  local origin="$SYNC_TMP/remote.git" repo="$SYNC_TMP/remote-keep" other="$SYNC_TMP/remote-other" bin="$SYNC_TMP/bin"
  git init -q --bare -b main "$origin"
  git clone -q "$origin" "$repo" 2>/dev/null
  git -C "$repo" commit -q --allow-empty -m init
  git -C "$repo" push -q origin main
  git -C "$repo" checkout -q -b t3
  git -C "$repo" push -q -u origin t3
  # 別の場所から origin の t3 だけを進め、手元は fetch だけする
  git clone -q -b t3 "$origin" "$other"
  git -C "$other" commit -q --allow-empty -m remote-work
  git -C "$other" push -q origin t3
  git -C "$repo" checkout -q main
  git -C "$repo" fetch -q origin
  # gh は呼ばれても何もしない
  mkdir -p "$bin"
  printf '#!/bin/sh\nexit 0\n' > "$bin/gh"
  chmod +x "$bin/gh"
  PATH="$bin:$PATH" "${SYNC[@]}" --branch t3 remote-keep > /dev/null 2>&1
  [[ "$(git -C "$origin" log t3 --format=%s)" == *remote-work* ]]
}
assert_exit_code 0 "sync: push で origin にだけある commit を消さない" sync_push_keeps_remote_commits
