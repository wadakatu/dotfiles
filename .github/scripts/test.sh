#!/usr/bin/env bash
# リポジトリ直下で実行。macOS の CI では PATH の先頭に Bash 3.2 を置く。
set -eu
failed=
for test_file in tests/*.sh; do
  # tmutil の代役が xattr と BSD find を使う。
  if [[ "$test_file" == tests/tm-exclude.sh && "$OSTYPE" != darwin* ]]; then
    continue
  fi
  echo "::group::$test_file"
  case "$test_file" in
    tests/branch-guard.sh) sh "$test_file" ;;
    *) bash "$test_file" ;;
  esac || failed="$failed $test_file"
  echo "::endgroup::"
done
if [[ -n "$failed" ]]; then
  echo "::error::failed:$failed"
  exit 1
fi
