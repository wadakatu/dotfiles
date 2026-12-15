# flake のソースを読み取り専用で検査する。手元の PATH やユーザー設定には依存しない。
{ pkgs, src }:
pkgs.runCommand "dotfiles-static" {
  nativeBuildInputs = [ pkgs.actionlint pkgs.shellcheck pkgs.python3 ];
} ''
  cd ${src}
  actionlint .github/workflows/*.yml
  find . -name '*.sh' -exec shellcheck --severity=error {} +
  export PYTHONPYCACHEPREFIX="$TMPDIR/pycache"
  python3 -m compileall -q agents
  python3 agents/claude/friction-report.py --self-check
  python3 - <<'PY'
  import json
  import pathlib
  import tomllib

  for path in pathlib.Path(".").rglob("*"):
      if path.suffix in (".json", ".toml") and path.is_file():
          print(f"Parsing {path}")
          with path.open("rb") as f:
              (json if path.suffix == ".json" else tomllib).load(f)
  PY
  touch "$out"
''
