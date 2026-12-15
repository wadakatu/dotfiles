# gh で書き込むときの対象リポ

- `gh` で書き込む（`issue comment` / `pr comment` / `issue create` / `pr create` / `edit` / `close` / `merge` / `review`）ときは、毎回 `-R <owner>/<repo>` を付ける。`gh` は cwd の git remote から対象リポを決めるので、番号だけだと同じ番号の別リポの issue / PR に書き込む。
- 読み取りでも、別のリポを触った後は付ける。

**Why:** 別のリポで `git grep` した直後に cwd がそのリポに移ったまま `gh issue comment <N>` を打ち、狙った issue ではなく cwd のリポの他人の PR（同じ番号）にコメントした（すぐ消した）。Bash ツールの cwd は `cd` の後も持ち越されることがあり、issue / PR の番号は複数のリポで重なる。
