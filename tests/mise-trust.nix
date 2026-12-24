# home/mise.nix は trusted_config_paths に /tmp/claude-<uid> への symlink を書く。
# 使っている版の mise が、設定値の symlink を解決して配下の mise.toml を信頼することを確かめる。
{ pkgs, mise }:
pkgs.runCommand "mise-trust-symlink" { nativeBuildInputs = [ mise ]; } ''
  export HOME="$TMPDIR/home" MISE_CONFIG_DIR="$TMPDIR/cfg" MISE_DATA_DIR="$TMPDIR/data" \
    MISE_STATE_DIR="$TMPDIR/state" MISE_CACHE_DIR="$TMPDIR/cache"
  mkdir -p "$HOME" "$TMPDIR/real/wt"
  printf '[env]\nA = "1"\n' >"$TMPDIR/real/wt/mise.toml"
  ln -s "$TMPDIR/real" "$TMPDIR/link"
  cd "$TMPDIR/real/wt"
  if MISE_TRUSTED_CONFIG_PATHS= mise current; then
    echo "FAIL 未信頼の mise.toml が通った (対照が効いていない)"; exit 1
  fi
  MISE_TRUSTED_CONFIG_PATHS="$TMPDIR/link" mise current || {
    echo "FAIL symlink の trusted_config_paths で信頼されない"; exit 1
  }
  touch "$out"
''
