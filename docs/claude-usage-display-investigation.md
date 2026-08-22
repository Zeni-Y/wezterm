# Claude Code Usage を WezTerm ステータスバーに表示する試み

## 目的

WezTerm のタブバー右側（時刻の隣）に Claude Code の 5h/7d レート制限使用率をリングメーター（○◔◑◕●）で常時表示したい。

## 環境

- WezTerm: Windows ネイティブ
- Claude Code: WSL (Ubuntu-24.04) 上で実行
- SSH: リモートサーバーに動的接続

---

## アーキテクチャの検討

### データソースの問題

Claude Code の 5h/7d レート制限使用率（`used_percentage`）を取得する方法は限られている。

| 方法                                       | 結果                                                     |
| ------------------------------------------ | -------------------------------------------------------- |
| `claude -p "/usage"`                       | 非対応（そのようなスキルはない）                         |
| `~/.claude/projects/**/*.jsonl` を直接読む | トークン数は取れるが**レート制限 % は存在しない**        |
| `ccusage` ツール                           | **コスト・ブロック情報**のみ。レート制限 % は提供しない  |
| Claude Code の `statusLine` フック         | **唯一の方法**。API レスポンス時に JSON を script へ流す |

### statusLine フックの仕組み

`~/.claude/settings.json` に以下を設定すると、Claude Code が API 呼び出しのたびに自動でコマンドを実行し、stdin に JSON を渡す。

```json
{
  "statusLine": {
    "type": "command",
    "command": "<任意のコマンド>"
  }
}
```

JSON の構造（Claude Code が提供するもの）:

```json
{
  "model": { "display_name": "claude-sonnet-4-6" },
  "context_window": { "used_percentage": 12.5 },
  "rate_limits": {
    "five_hour": { "used_percentage": 23.1 },
    "seven_day": { "used_percentage": 5.4 }
  }
}
```

---

## 実装した内容

### 1. データの橋渡し（WSL → Windows）

WSL の `settings.json` に `tee` を使って JSON をキャッシュファイルに書き出す。

```json
// /home/zenimoto/.claude/settings.json
{
  "statusLine": {
    "type": "command",
    "command": "tee ~/.config/.claude/status_cache.json"
  }
}
```

`tee` は Linux 標準コマンドで、stdin をそのままファイルに書き出す。外部スクリプト不要。

### 2. WezTerm (Lua) での読み取りと表示

`appearance.lua` に以下を実装:

- **`read_rate_limits()`**: `\\wsl$\Ubuntu-24.04\home\zenimoto\.config\.claude\status_cache.json` を読んで JSON をパース
- **`append_claude_meter()`**: 60 秒キャッシュ付きで右ステータスにリングメーターを追加
- **`get_ssh_host()`**: OSC 7 またはペインタイトルからリモートホスト名を検出
- **`maybe_fetch_remote_cache()`**: SSH 接続中は `wsl.exe` 経由で非同期 SSH フェッチ

### 3. リングメーター表示

```
│ 5h ◔ 23%  7d ○ 5%  2026/04/07 15:00:00
```

| 記号 | 使用率  |
| ---- | ------- |
| ○    | 0〜24%  |
| ◔    | 25〜49% |
| ◑    | 50〜74% |
| ◕    | 75〜99% |
| ●    | 100%    |

色は緑 → 黄 → 赤のグラデーション。

---

## 断念した理由

**Claude Code が `rate_limits` を JSON に含めない**。

`statusLine` フックが受け取る JSON には `context_window` や `model` は含まれていたが、`rate_limits.five_hour.used_percentage` 等が存在しなかった。原因として考えられるもの:

- Claude Code のバージョンによって出力フィールドが異なる
- `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` 等の環境設定で API 取得が抑制されている
- 使用しているプランでレート制限情報がサポートされていない

---

## 作成したファイル（残存・削除可）

| ファイル                   | 内容                                                |
| -------------------------- | --------------------------------------------------- |
| `~/.claude/statusline.py`  | Python 版 Pattern3 スクリプト（不使用）             |
| `~/.claude/statusline.ps1` | PowerShell 版（stdin → ファイル書き出し）（不使用） |
| `~/.claude/statusline.js`  | Node.js 版（stdin → ファイル書き出し）（不使用）    |

これらは削除しても問題ない。

---

## 今後の実現可能性

将来 Claude Code が `rate_limits` を確実に出力するようになった場合、以下の構成で実現できる：

1. WSL `~/.claude/settings.json` に `tee ~/.config/.claude/status_cache.json` を設定
2. WezTerm `appearance.lua` に `read_rate_limits()` と `append_claude_meter()` を追加
3. SSH リモート対応が必要なら `maybe_fetch_remote_cache()` も追加
