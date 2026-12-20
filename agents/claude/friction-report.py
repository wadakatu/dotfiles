#!/usr/bin/python3
"""~/.claude/projects のセッションログから、N 日間の空振り・摩擦を数える。

使い方: python3 agents/claude/friction-report.py [日数=14] [--until YYYY-MM-DD]
        python3 agents/claude/friction-report.py --self-check

設定を変える前後で同じ数字を取り直して比べるための道具。--until を付けると、その日の 0 時 (JST) までの
N 日間を数える (既定は今まで)。期間の長さが違う回も比べられるよう、件数にはツール呼び出し 1,000 回あたりを添える。
判定は文言の一致に頼るので、Claude Code のメッセージが変わると黙って 0 になる。--self-check はその判定だけを確かめる。
"""

from __future__ import annotations

import argparse
import collections
import datetime
import functools
import glob
import json
import os
import re
import shlex
import tempfile

ROOT = os.path.expanduser("~/.claude/projects")
JA = re.compile(r"[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff66-\uff9f]")  # かな・漢字・半角カナ
# 人の入力に見えるが、実際はハーネスやコマンドが差し込んだもの
BOILER = re.compile(r"^(This session is being continued|<bash-|<command-|<local-command|<task-notification|Caveat:"
                    r"|\[Request interrupted|<system-reminder|# auto memory|Generate a short git branch|Reply with"
                    r"|Name this chat|reply with OK|<user-prompt-submit-hook)")
BASH_SIGS = [
    ("no matches found", re.compile(r"no matches found")),
    ("command not found", re.compile(r"command not found")),
    ("bad substitution / unbound variable", re.compile(r"bad substitution|unbound variable")),
    ("No such file or directory", re.compile(r"[Nn]o such file or directory")),
]
CTX_BUCKETS = ("<100k", "100-200k", "200-300k", "300-400k", ">=400k")
# heredoc の本文は文書やスクリプトの中身で、実行されるコマンドではない
HEREDOC = re.compile(r"<<-?[ \t]*(['\"]?)(\w+)\1[^\n]*\n.*?\n[ \t]*\2[ \t]*(?=\n|$)", re.S)
SEPARATORS = ";&|()\n"
SHELL_KEYWORDS = {"{", "}", "!", "if", "then", "else", "elif", "while", "until", "do", "time"}
PREP_FAILURES = [
    ("vendor/autoload.php が無い", re.compile(r"vendor/autoload\.php\S*:? No such file"
                                          r"|vendor/autoload\.php[^\n]*[Ff]ailed to open stream"
                                          r"|[Ff]ailed opening required[^\n]*vendor/autoload\.php")),
    ("mise の未 trust", re.compile(r"^mise (?:ERROR|WARN)\b[^\n]*not trusted", re.M)),
    ("already checked out", re.compile(r"^fatal: [^\n]*is already (?:checked out|used by worktree) at", re.M)),
]
GIT_OPS = ("commit", "switch", "checkout")
# エージェントが使い捨ての clone を置く場所。ここの主 checkout は人が作業する checkout ではない
# gettempdir() は書き込みを試すので、読み取り専用の環境でも読み込めるよう TMPDIR を直接読む
SCRATCH_ROOTS = tuple(os.path.realpath(p) + "/" for p in (
    "/tmp", "/private/tmp", os.environ.get("TMPDIR") or "/tmp", os.path.expanduser("~/.claude")))
JST = datetime.timezone(datetime.timedelta(hours=9))


def no_japanese(text: str) -> bool:
    # 英語の判定ではない。コードだけの応答も入り、中国語は日本語の側に入る
    return not JA.search(text)


def head_words(cmd: str) -> str:
    # 先頭の cd と VAR=... を飛ばし、オプションや引数が出るまでの 3 語まで (gh pr merge、git grep)
    cmd = re.sub(r"^(cd [^;&]+(&&|;)\s*)+", "", cmd.strip())
    cmd = re.sub(r"^([A-Za-z_]\w*=\S+\s*;?\s*)+", "", cmd)
    words = cmd.split()[:3]
    n = next((i for i, w in enumerate(words) if i and not re.fullmatch(r"[a-z][\w-]*", w)), len(words))
    return " ".join(words[:n])


def classify_denial(result: str, tool: str, inp: dict) -> tuple[str, str] | None:
    """拒否なら (原因, 内訳)、拒否でなければ None。

    拒否のメッセージは書き出しが決まっているので、書き出しで判定する。本文のどこかで探すと、
    ログを grep した Bash の出力まで拒否と数える。権限ルールの拒否はコマンド全文を挟むので、末尾は全文から探す。
    """
    r = result.lstrip()
    if r.startswith("The server-side auto mode classifier gave no verdict"):
        return "auto mode の分類器", "gave no verdict"
    if r.startswith("Permission for this action was denied by the Claude Code auto mode classifier"):
        m = re.search(r"Reason: (?:\[([^\]]+)\]|([^.(]+))", r[:600])
        return "auto mode の分類器", (m.group(1) or m.group(2)).strip()[:70] if m else "?"
    if re.match(r"PreToolUse:\S+ hook (error|blocking)", r):
        m = re.search(r"hook error: \[([^\]]+)\]|from command: \"?([^\s\"]+)", r[:600])
        return "hook", os.path.basename(m.group(1) or m.group(2)) if m else "?"
    if r.startswith("Permission for this command was denied by a built-in Claude Code safety check"):
        return "組み込みの安全チェック", tool
    if r.startswith("Permission to ") and "has been denied" in r:
        detail = f"{tool} {head_words(str(inp.get('command') or ''))}".strip()
        return "権限ルール", detail + (" (don't ask mode)" if "don't ask mode" in r else "")
    if r.startswith("The user doesn't want to proceed"):
        return "ユーザーによる拒否", tool
    return None


def cwd_side(path: str, cwd: str) -> str:
    # 文字列の前方一致だと、隣の worktree (<cwd>-foo/...) まで中と数えるので、パスの区切りで比べる
    if not cwd or not path:
        return "cwd 不明"
    cwd = os.path.normpath(cwd)
    path = os.path.normpath(os.path.join(cwd, path))
    return "cwd の中" if os.path.commonpath([path, cwd]) == cwd else "cwd の外"


def bash_sig(result: str) -> str:
    if result.strip() == "Exit code 1":
        return "exit 1 (出力なし)"
    for name, rx in BASH_SIGS:
        if rx.search(result):
            return name
    return "その他"


def segments(cmd: str) -> list[list[str]]:
    """Bash のコマンドを、区切り (; & | 改行) ごとの単語の列に分ける。

    サブシェルの出入りは ["("] / [")"] の列で示す。$( … ) の中は読み飛ばし、外の語は "$" を含む 1 語として残す。
    リダイレクトとその行き先は落とす。
    """
    cmd = HEREDOC.sub(lambda m: m.group(0).split("\n", 1)[0], cmd.replace("\\\n", " "))
    # shlex は語の途中の # (${p#* }) もコメントにするので、空白の後でない # は退避して戻す。
    # コメントは改行まで読み捨てられるので、行頭に区切りを足して次の行と繋がらないようにする
    cmd = re.sub(r"(?<=\S)#", "\0", cmd).replace("\n", "\n;")
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=SEPARATORS + "<>")
    lex.whitespace, lex.whitespace_split = " \t\r", True
    try:
        tokens = [t.replace("\0", "#") for t in lex]
    except ValueError:  # 閉じていない引用符。区切りだけで粗く分ける
        tokens = re.sub(r"[;&|()\n]+", " ; ", cmd).split()
    out, cur, skip, subst = [], [], False, 0
    for t in tokens:
        if t and not t.strip(SEPARATORS + "<>"):  # 記号の並び。shlex は続く記号を 1 語にする (");" "2>&1" の ">&")
            for i, ch in enumerate(t):
                if subst:
                    subst += (ch == "(") - (ch == ")")
                elif ch == "(" and i == 0 and cur and cur[-1].endswith("$"):
                    subst = 1
                elif ch in "<>":
                    if cur and cur[-1].isdigit():
                        cur.pop()
                    skip = True
                elif ch in "()":
                    out += [cur, [ch]]
                    cur = []
                else:
                    out.append(cur)
                    cur = []
        elif subst:
            continue
        elif skip:
            skip = False
        elif cur or t not in SHELL_KEYWORDS:  # { mise trust; } や do cp … の予約語は文頭から外す
            cur.append(t)
    return [s for s in out + [cur] if s]


def expand(p: str, env: dict[str, str | None]) -> str | None:
    # 同じコマンドで代入した変数 (W=/abs; git -C ${W}) だけを展開する。それ以外の変数や置換は引けない
    p = re.sub(r"\$\{(\w+)\}|\$(\w+)", lambda m: env.get(m.group(1) or m.group(2)) or "$", p)
    return None if "$" in p or "`" in p else p


def resolve(base: str | None, p: str, env: dict[str, str | None]) -> str | None:
    p = expand(p, env)
    if base is None or p is None or p == "-":
        return None
    return os.path.normpath(os.path.join(base, os.path.expanduser(p)))


def git_ops(cmd: str, cwd: str | None) -> list[tuple[str, str | None]]:
    """コマンド中の git commit / push / switch / checkout <branch> と、その行き先 (引けなければ None)。"""
    ops, env, stack = [], {}, []
    for words in segments(cmd):
        if words == ["("]:  # サブシェルの cd や代入は外に漏れない
            stack.append((cwd, dict(env)))
            continue
        if words == [")"]:
            cwd, env = stack.pop() if stack else (cwd, env)
            continue
        words = words[1:] if words[0] == "export" else words
        assigns = []
        while words and re.fullmatch(r"[A-Za-z_]\w*=.*", words[0]):
            assigns.append(words.pop(0).split("=", 1))
        if not words:  # 代入だけの文。コマンドの前に付けた代入はそのコマンドにしか効かないので覚えない
            env.update((k, expand(v, env)) for k, v in assigns)
            continue
        if words[0] in ("cd", "pushd"):
            cwd = resolve(cwd, words[1] if len(words) > 1 else "~", env)
            continue
        if os.path.basename(words[0]) != "git":
            continue
        d, i = cwd, 1
        while i < len(words) and words[i].startswith("-"):
            w = words[i]
            if w in ("-C", "-c", "--git-dir", "--work-tree", "--namespace"):
                d = resolve(d, words[i + 1], env) if w == "-C" and i + 1 < len(words) else d
                d = None if w in ("--git-dir", "--work-tree") else d
                i += 2
            else:
                d = None if w.startswith(("--git-dir=", "--work-tree=")) else d
                i += 1
        if i >= len(words):
            continue
        sub, args = words[i], words[i + 1:]
        if sub == "checkout":
            pos = [a for a in args if not a.startswith("-")]
            if "--" in args or not ({"-b", "-B"} & set(args) or (len(pos) == 1 and pos[0] != ".")):
                continue
        elif sub not in ("commit", "switch", "push"):
            continue
        ops.append((sub, d))
    return ops


@functools.lru_cache(maxsize=None)
def repo_of(d: str) -> tuple[str, bool] | None:
    """d を含む checkout の (共有の .git, linked か)。リポの外なら None。git を起動せず .git を読む。"""
    p = d
    while True:
        g = os.path.join(p, ".git")
        if os.path.isdir(g):
            return os.path.realpath(g), False
        if os.path.isfile(g):
            with open(g, errors="replace") as f:
                m = re.match(r"gitdir:\s*(.+)", f.read().strip())
            gd = os.path.normpath(os.path.join(p, m.group(1))) if m else g
            # <共有の .git>/worktrees/<name>
            common = os.path.dirname(os.path.dirname(gd)) if os.path.basename(os.path.dirname(gd)) == "worktrees" else gd
            return os.path.realpath(common), True
        parent = os.path.dirname(p)
        if parent == p:
            return None
        p = parent


def checkout_kind(d: str | None, root: str | None, scratch: tuple[str, ...] = SCRATCH_ROOTS) -> str:
    """git の行き先 d を、セッションの根 root のリポと比べて分ける。判定は今のファイルシステムで行う。"""
    if d is None:
        return "分類不能 (変数など)"
    if root and not os.path.isdir(root) and os.path.commonpath([d, root]) == root:
        return "セッションと同じリポ"  # 消えた worktree で起動し、その中で作業した
    # 消えた worktree は親をたどると外側のリポに当たるので、今あるパスだけを判定する。
    # 消した worktree はディレクトリだけ残ることがあるので、リポでないパスも同じ扱いにする
    target = repo_of(os.path.realpath(d)) if os.path.isdir(d) else None
    if target is None or not (root and os.path.isdir(root)):
        return "分類不能 (今はリポでないパス)"
    mine = repo_of(os.path.realpath(root))
    if mine and mine[0] == target[0]:
        return "セッションと同じリポ"
    if not target[1] and os.path.realpath(d).startswith(scratch):
        return "一時領域の clone"
    if mine is None:  # ~/www などリポの外で起動し、cd した先で作業するセッション
        return "根がリポの外の linked worktree" if target[1] else "根がリポの外の主 checkout"
    return "よその linked worktree" if target[1] else "よその主 checkout"


def prep_steps(cmd: str) -> set[str]:
    found = set()
    for w in segments(cmd):
        if w[0] == "cp" and any(re.fullmatch(r"-[a-zA-Z]*a[a-zA-Z]*", x) for x in w) and any(
                os.path.basename(x.rstrip("/")) == "vendor" for x in w[1:]):
            found.add("cp -a …/vendor")
        if w[:2] == ["mise", "trust"]:
            found.add("mise trust")
        if "--ignore-scripts" in w:
            found.add("--ignore-scripts")
    return found


def prep_failure(output: str) -> str | None:
    return next((name for name, rx in PREP_FAILURES if rx.search(output)), None)


def ts(e: dict) -> float | None:
    try:
        return datetime.datetime.fromisoformat(e["timestamp"].replace("Z", "+00:00")).timestamp()
    except (KeyError, AttributeError, ValueError):
        return None


def text_of(c) -> str:
    if isinstance(c, str):
        return c
    if isinstance(c, list):
        return "\n".join(x.get("text") or "" if x.get("type") == "text" else text_of(x.get("content"))
                         for x in c if isinstance(x, dict))
    return ""


def is_human(e: dict) -> bool:
    if e.get("isMeta") or e.get("isCompactSummary") or e.get("isSidechain"):
        return False
    if e.get("promptSource") in ("system", "sdk") or (e.get("origin") or {}).get("kind") in ("peer", "task", "hook"):
        return False
    content = (e.get("message") or {}).get("content")
    if isinstance(content, list) and any(isinstance(x, dict) and x.get("type") == "tool_result" for x in content):
        return False
    txt = text_of(content).strip()
    return bool(txt) and not BOILER.match(txt)


class Report:
    def __init__(self) -> None:
        self.c = collections.defaultdict(collections.Counter)
        self.sess = collections.defaultdict(collections.Counter)  # (project, session) -> human / en / long / compact
        self.tool_calls = 0

    def process(self, path: str, key: tuple[str, str], sub: bool, since: float, until: float) -> None:
        c, s = self.c, self.sess[key]
        pending = {}
        usage = {}  # 同じリクエストが複数行に記録されるので、最後の行の usage を採る
        root = None  # セッションの根。最初に記録された cwd
        for line in open(path, encoding="utf-8", errors="replace"):
            if line.startswith(('{"type":"api-request', '{"type":"file-history')):
                continue
            try:
                e = json.loads(line)
            except ValueError:
                continue
            root = root or e.get("cwd")
            t = ts(e)
            msg = e.get("message") or {}
            content = msg.get("content")
            if t is None or t < since:
                # 期間の直前の入力やツール呼び出しにも、期間内の応答や結果が続くので覚えておく
                if e.get("type") == "assistant" and isinstance(content, list):
                    pending.update((x.get("id"), (x.get("name"), x.get("input") or {}))
                                   for x in content if isinstance(x, dict) and x.get("type") == "tool_use")
                elif e.get("type") == "user" and not sub and is_human(e):
                    s["human"] += 1
                continue
            if t >= until:
                continue
            s["main"] |= not sub  # 期間内の行があるセッションだけを数える
            if e.get("type") == "system" and e.get("subtype") == "compact_boundary":
                c["compact"][str((e.get("compactMetadata") or {}).get("trigger"))] += 1
                s["compact"] += 1
            elif e.get("type") == "assistant":
                u = msg.get("usage")
                if u and msg.get("id") and msg.get("model") != "<synthetic>":
                    usage[(msg["id"], e.get("requestId"))] = u
                for x in content if isinstance(content, list) else []:
                    if not isinstance(x, dict):
                        continue
                    # <synthetic> は API エラーなどをハーネスが書いたもので、モデルの応答ではない
                    if (x.get("type") == "text" and not sub and msg.get("model") != "<synthetic>"
                            and len(x.get("text", "").strip()) >= 80):
                        s["long"] += 1
                        s["en"] += no_japanese(x["text"])
                    elif x.get("type") == "tool_use":
                        name, inp = x.get("name"), x.get("input") or {}
                        pending[x.get("id")] = (name, inp)
                        self.tool_calls += 1
                        if name == "Skill":
                            c["skill"][str(inp.get("skill"))] += 1
                        elif name == "Agent":
                            c["agent"][f"{inp.get('subagent_type') or '(既定)'} × model={inp.get('model') or '-'}"] += 1
                        elif name == "Read":
                            fp = str(inp.get("file_path") or "")
                            if "/memory/" in fp or ".claude-shared-memory/" in fp:
                                c["memory_read"][os.path.basename(fp)] += 1
                        elif name == "Bash":
                            cmd = str(inp.get("command") or "")
                            for op, d in git_ops(cmd, e.get("cwd")):
                                if op in GIT_OPS:
                                    c["git:" + op][checkout_kind(d, root)] += 1
                            for step in prep_steps(cmd):
                                c["prep"][step] += 1
            elif e.get("type") == "user" and isinstance(content, list) and any(
                    isinstance(x, dict) and x.get("type") == "tool_result" for x in content):
                for x in content:
                    if not (isinstance(x, dict) and x.get("type") == "tool_result"):
                        continue
                    name, inp = pending.pop(x.get("tool_use_id"), ("?", {}))
                    r = text_of(x.get("content"))
                    failure = prep_failure(r) if name == "Bash" else None  # 失敗しても exit 0 のことがある
                    if failure:
                        c["prep_fail"][failure] += 1
                    if not x.get("is_error"):
                        continue
                    denial = classify_denial(r, name, inp)
                    if denial:
                        c["denial"][denial[0]] += 1
                        c["denial:" + denial[0]][denial[1]] += 1
                        if denial == ("hook", "branch-guard.sh"):
                            c["branch_guard"]["拒否"] += 1
                            # 実際に commit / push するコマンドが無いのに止めた (引用符や heredoc の中の文字列に当たった)
                            ops = git_ops(str(inp.get("command") or ""), e.get("cwd"))
                            c["branch_guard"]["うち誤拒否の目安"] += not any(op in ("commit", "push") for op, _ in ops)
                    elif name in ("Edit", "Write") and "has not been read" in r:
                        where = cwd_side(str(inp.get("file_path") or ""), e.get("cwd") or "")
                        c["not_read"][f"{name} {where} ({'sub' if sub else 'main'})"] += 1
                    elif name == "Bash":
                        c["bash"][bash_sig(r)] += 1
            elif e.get("type") == "user" and not sub and is_human(e):
                s["human"] += 1
        # advisor を挟んだリクエストは、トップレベルが複数回の呼び出しの合算になるので iterations ごとに数える
        for u in (it for u in usage.values() for it in u.get("iterations") or [u] if it.get("type") != "advisor_message"):
            cr = u.get("cache_read_input_tokens") or 0
            ctx = (u.get("input_tokens") or 0) + (u.get("cache_creation_input_tokens") or 0) + cr
            b = CTX_BUCKETS[min(int(ctx // 100_000), 4)]
            kind = "sub" if sub else "main"
            c["ctx:" + kind][b] += 1
            c["ctx_read:" + kind][b] += cr

    def print(self, since: float, until: float) -> None:
        c = self.c

        def n(v: int) -> str:  # 件数と、ツール呼び出し 1,000 回あたり
            return f"{v:6,} {v * 1000 / (self.tool_calls or 1):6.2f}/1k"

        def total(v: int) -> str:
            return f"計 {v:,}、{v * 1000 / (self.tool_calls or 1):.2f}/1k"

        human = [s for s in self.sess.values() if s["human"] and s["main"]]
        en, long_ = sum(s["en"] for s in human), sum(s["long"] for s in human)
        since_s, until_s = (datetime.datetime.fromtimestamp(x, JST).strftime("%Y-%m-%d %H:%M") for x in (since, until))
        print(f"期間: {since_s} 〜 {until_s} (JST)")
        print(f"セッション {sum(s['main'] for s in self.sess.values())} 本 (人が入力したもの {len(human)} 本)、"
              f"ツール呼び出し {self.tool_calls:,} 回 (/1k の分母)")

        print("\n== 日本語の文字を含まない応答 (80 字以上。人が入力したセッションのメインスレッドの text ブロック)")
        print(f"  {en:,} / {long_:,} ({en / (long_ or 1):.1%})、3 個以上出たセッション {sum(s['en'] >= 3 for s in human)} 本")

        print(f"\n== ツール呼び出しの拒否 ({total(sum(c['denial'].values()))})")
        for cause, v in c["denial"].most_common():
            print(f"  {n(v)} {cause}")
            for k, w in c["denial:" + cause].most_common(10):
                print(f"    {n(w)} {k}")

        print(f"\n== Edit / Write の has not been read ({total(sum(c['not_read'].values()))})")
        for k, v in c["not_read"].most_common():
            print(f"  {n(v)} {k}")

        failures = {k: v for k, v in c["bash"].items() if k != "exit 1 (出力なし)"}
        print(f"\n== Bash の失敗 ({total(sum(failures.values()))})")
        for k, v in sorted(failures.items(), key=lambda kv: -kv[1]):
            print(f"  {n(v)} {k}")
        print(f"  {n(c['bash']['exit 1 (出力なし)'])} exit 1 (出力なし。失敗に数えない別枠)")

        print("\n== worktree の準備とよその主 checkout (tool_use のコマンドと Bash の結果から)")
        print("  git の行き先 (セッションの根のリポと比べる。行き先は今のファイルシステムで引く)")
        for op in GIT_OPS:
            label = "checkout <branch>" if op == "checkout" else op
            print(f"    {label}: " + "、".join(f"{k} {v:,}" for k, v in c["git:" + op].most_common()))
        for title, k, keys in (("手作業の準備 (呼び出し数)", "prep", ("cp -a …/vendor", "mise trust", "--ignore-scripts")),
                               ("準備漏れの失敗 (Bash の結果数)", "prep_fail", [x[0] for x in PREP_FAILURES]),
                               ("branch-guard", "branch_guard", ("拒否", "うち誤拒否の目安"))):
            print(f"  {title}")
            for name in keys:
                print(f"    {n(c[k][name])} {name}")

        print("\n== compaction")
        for k in ("auto", "manual"):
            print(f"  {n(c['compact'][k])} {k}")
        print(f"  5 回以上のセッション {sum(s['compact'] >= 5 for s in self.sess.values())} 本")

        print("\n== リクエストあたりの文脈 (件数 / cache read トークン)")
        for kind in ("main", "sub"):
            print(f"  {kind}")
            for b in CTX_BUCKETS:
                print(f"    {b:9} {c['ctx:' + kind][b]:7,} {c['ctx_read:' + kind][b]:15,}")

        for title, k in (("Skill の呼び出し", "skill"), ("Agent の呼び出し (subagent_type × model 指定)", "agent"),
                         ("メモリファイルの Read", "memory_read")):
            print(f"\n== {title} ({total(sum(c[k].values()))})")
            for name, v in c[k].most_common(15):
                print(f"  {n(v)} {name}")


def self_check() -> None:
    assert no_japanese("The tests pass and the PR is ready for review, so I will push the branch now and report.")
    assert not no_japanese("テストが通ったので push します。The PR is ready for review and the branch is pushed.")
    assert not no_japanese("Fixed the bug in 設定 loading, the rest of this sentence is in English only.")
    cases = [
        ("Permission for this action was denied by the Claude Code auto mode classifier. Reason: [Git Destructive]. If",
         "Bash", {}, ("auto mode の分類器", "Git Destructive")),
        ("Permission for this action was denied by the Claude Code auto mode classifier. Reason: Blocked by classifier. If",
         "Bash", {}, ("auto mode の分類器", "Blocked by classifier")),
        ("PreToolUse:Bash hook error: [~/.claude/hooks/branch-guard.sh]: branch-guard: HEAD is on protected branch",
         "Bash", {}, ("hook", "branch-guard.sh")),
        ("Permission for this command was denied by a built-in Claude Code safety check, not by the user.",
         "Bash", {}, ("組み込みの安全チェック", "Bash")),
        ("Permission to use Bash has been denied because Claude Code is running in don't ask mode.",
         "Bash", {"command": "cd /x && FOO=1 gh pr merge 1"}, ("権限ルール", "Bash gh pr merge (don't ask mode)")),
        ("Permission to use Bash with command grep -rn \"X\" .env has been denied.",
         "Bash", {"command": "grep -rn \"X\" .env"}, ("権限ルール", "Bash grep")),
        ("Permission to read /a/.env has been denied.", "Read", {}, ("権限ルール", "Read")),
        ("The server-side auto mode classifier gave no verdict (the response ended before its verdict arrived)",
         "Edit", {}, ("auto mode の分類器", "gave no verdict")),
        ("The user doesn't want to proceed with this tool use.", "AskUserQuestion", {}, ("ユーザーによる拒否", "AskUserQuestion")),
    ]
    for r, tool, inp, want in cases:
        assert classify_denial(r, tool, inp) == want, (r, classify_denial(r, tool, inp))
    long_cmd = "rg -n " + "x" * 700
    assert classify_denial(f"Permission to use Bash with command {long_cmd} has been denied.", "Bash",
                           {"command": long_cmd}) == ("権限ルール", "Bash rg")
    assert classify_denial("Exit code 1\nfoo", "Bash", {}) is None
    assert classify_denial("Exit code 0\nlog.jsonl: The user doesn't want to proceed / has been denied", "Bash", {}) is None
    assert classify_denial("Exit code 1\nlog.jsonl: PreToolUse:Bash hook error: [~/.claude/hooks/branch-guard.sh]",
                           "Bash", {}) is None
    assert cwd_side("/w/app/x.php", "/w/app/") == "cwd の中"
    assert cwd_side("/w/app-2/x.php", "/w/app") == "cwd の外"
    assert cwd_side("src/x.php", "/w/app") == "cwd の中" and cwd_side("../app-2/x.php", "/w/app") == "cwd の外"
    assert cwd_side("/w/app/x.php", "") == "cwd 不明"
    assert bash_sig("Exit code 1") == "exit 1 (出力なし)"
    assert bash_sig("Exit code 1\n(eval):1: no matches found: *.txt") == "no matches found"
    assert bash_sig("Exit code 1\nsome output") == "その他"
    with tempfile.TemporaryDirectory() as tmp:
        tmp = os.path.realpath(tmp)
        app, other, wt = (os.path.join(tmp, x) for x in ("app", "other", "wt"))
        os.makedirs(f"{app}/.git/worktrees/wt")
        os.makedirs(f"{other}/.git/worktrees/x")
        os.makedirs(f"{other}/sub")
        os.makedirs(wt)
        with open(f"{wt}/.git", "w") as f:
            f.write(f"gitdir: {other}/.git/worktrees/x\n")
        kind = functools.partial(checkout_kind, scratch=())  # tmp 自体が一時領域の下にある
        assert checkout_kind(other, app, scratch=(tmp + "/",)) == "一時領域の clone"
        assert checkout_kind(other, other, scratch=(tmp + "/",)) == "セッションと同じリポ"
        assert checkout_kind(wt, app, scratch=(tmp + "/",)) == "よその linked worktree"
        assert kind(other, app) == "よその主 checkout"
        assert kind(f"{other}/sub", app) == "よその主 checkout"
        assert kind(wt, app) == "よその linked worktree"
        assert kind(wt, other) == "セッションと同じリポ"
        assert kind(other, wt) == "セッションと同じリポ"
        assert kind(tmp, app) == "分類不能 (今はリポでないパス)"
        assert kind(f"{tmp}/gone/sub", f"{tmp}/gone") == "セッションと同じリポ"
        assert kind(other, f"{tmp}/gone") == "分類不能 (今はリポでないパス)"
        assert kind(other, tmp) == "根がリポの外の主 checkout"
        assert kind(wt, tmp) == "根がリポの外の linked worktree"
        assert kind(None, app) == "分類不能 (変数など)"
        assert kind(f"{tmp}/gone", app) == "分類不能 (今はリポでないパス)"
        assert [(op, kind(d, app)) for op, d in git_ops(f"git -C {other} commit -m x", app)] == [
            ("commit", "よその主 checkout")]
        assert [(op, kind(d, app)) for op, d in git_ops(f'cd {other} && git switch -c feat/x', app)] == [
            ("switch", "よその主 checkout")]
        assert [(op, kind(d, app)) for op, d in git_ops('git -C "${WT}" commit -m x', app)] == [
            ("commit", "分類不能 (変数など)")]
        assert [(op, kind(d, app)) for op, d in git_ops(
            f'T={tmp}; export W="$T/wt"; FOO=$(pwd) git -C "${{W}}" commit -m x && cd $FOO && git commit', app)] == [
            ("commit", "よその linked worktree"), ("commit", "分類不能 (変数など)")]
        assert [(op, kind(d, app)) for op, d in git_ops("git -C ../wt checkout -b x", app)] == [
            ("checkout", "よその linked worktree")]
    assert git_ops("git checkout -- a.txt; git checkout .; git status", "/w") == []
    assert git_ops("git checkout main 2>&1 | tail -1", "/w") == [("checkout", "/w")]
    assert git_ops('git commit -m "a\nb; git push"\ngit push', "/w") == [("commit", "/w"), ("push", "/w")]
    assert git_ops("cat > f.md <<'EOF'\ngit commit -m x\nEOF\necho done", "/w") == []
    assert git_ops('echo "git commit" | grep commit', "/w") == []
    assert prep_steps("cp -a /r/vendor ./vendor && mise trust && pnpm i --ignore-scripts") == {
        "cp -a …/vendor", "mise trust", "--ignore-scripts"}
    assert prep_steps("rg -n 'mise trust|--ignore-scripts|cp -a x/vendor' rules/") == set()
    assert prep_steps("{ mise trust -q a.toml && x; }; for n in 1 2; do cp -ac vendor $W/vendor; done") == {
        "mise trust", "cp -a …/vendor"}
    assert git_ops("if true; then git -C /a commit -m x; fi", "/w") == [("commit", "/a")]
    assert git_ops("b=${p#* }; git -C /a commit -m x # git push", "/w") == [("commit", "/a")]
    assert git_ops("printf '%s' 'PR の #1 対応' > m; git -C /a commit -F m", "/w") == [("commit", "/a")]
    assert git_ops("git status # check\ngit commit -m x", "/w") == [("commit", "/w")]
    assert git_ops("(cd /a && git status); git commit -m x", "/w") == [("commit", "/w")]
    assert git_ops("x=$(cd /a && pwd); git commit", "/w") == [("commit", "/w")]
    assert git_ops("git -C $(pwd) commit -m x && git -C /a push", "/w") == [("commit", None), ("push", "/a")]
    for out, want in [("ls: vendor/autoload.php: No such file or directory", "vendor/autoload.php が無い"),
                      ("PHP Warning:  require(/a/vendor/autoload.php): Failed to open stream: No such file",
                       "vendor/autoload.php が無い"),
                      ("Fatal error: Uncaught Error: Failed opening required '/a/vendor/autoload.php' (x)",
                       "vendor/autoload.php が無い"),
                      ("mise ERROR Config files in /a/mise.toml are not trusted.", "mise の未 trust"),
                      ("fatal: 'feat/x' is already used by worktree at '/a'", "already checked out"),
                      ("fatal: 'feat/x' is already checked out at '/a'", "already checked out"),
                      ("12: - 準備漏れの失敗: `vendor/autoload.php` が無い、mise の未 trust", None)]:
        assert prep_failure(out) == want, (out, prep_failure(out))
    print("self-check ok")


def main() -> None:
    ap = argparse.ArgumentParser(description="セッションログから N 日間の空振り・摩擦を数える")
    ap.add_argument("days", nargs="?", type=int, default=14)
    ap.add_argument("--until", type=datetime.date.fromisoformat, help="この日の 0 時 (JST) まで。既定は今")
    ap.add_argument("--self-check", action="store_true")
    args = ap.parse_args()
    if args.self_check:
        return self_check()
    end = (datetime.datetime.combine(args.until, datetime.time(), JST) if args.until
           else datetime.datetime.now(JST))
    since, until = (end - datetime.timedelta(days=args.days)).timestamp(), end.timestamp()
    rep = Report()
    # サブエージェントのログは <project>/<session>/subagents/ の下。親のログが期間外でも、子だけ期間内に書かれることがある
    for path in glob.glob(f"{ROOT}/*/*.jsonl") + glob.glob(f"{ROOT}/*/*/subagents/**/*.jsonl", recursive=True):
        if os.path.getmtime(path) < since:
            continue
        proj, rest = os.path.relpath(path, ROOT).split("/", 1)
        sub = "/subagents/" in path
        rep.process(path, (proj, rest.split("/")[0].removesuffix(".jsonl")), sub, since, until)
    rep.print(since, until)


if __name__ == "__main__":
    main()
