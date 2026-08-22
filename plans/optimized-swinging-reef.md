# Plan: Claude Usage Ring Meter (SSH Remote Support)

## Context

WezTerm は Windows で動作し、Claude Code は WSL または SSH 先のリモートサーバー上で動く。
`statusLine` フックが書き出す `status_cache.json` を WezTerm が読んで 5h/7d リングメーターを表示したいが、
SSH 先は動的（その都度変わる）。そのため WezTerm がアクティブペインのホスト名を検出し、
リモートファイルを 60 秒ごとに非同期で手元に取り込む仕組みを追加する。

---

## 全体フロー

```
[WSL の場合]
  Claude Code (WSL) → tee → /mnt/c/Users/zeki1/.claude/status_cache.json
                                           ↑
                               WezTerm が直接読む（既存動作）

[SSH 先の場合]
  Claude Code (remote) → tee → ~/.claude/status_cache.json  (リモート)
                                           ↓  60秒ごとに非同期コピー
  WezTerm が os.execute で wsl.exe 経由の ssh を起動 (& でバックグラウンド)
     → /mnt/c/Users/zeki1/.claude/status_cache.json  (ローカル上書き)
                                           ↑
                               WezTerm が直接読む（既存と同じ）
```

---

## 変更ファイル

### 1. `/mnt/c/Users/zeki1/.config/wezterm/appearance.lua` (変更)

#### 追加する関数: `get_ssh_host(pane)`

アクティブペインのリモートホスト名を取得する。

1. **OSC 7 優先**: `pane:get_current_working_dir()` の `.host` フィールドを確認
   - `localhost` または空 → ローカル（スキップ）
   - それ以外 → リモートホスト名として使用
2. **フォールバック**: `pane:get_title()` から `@hostname` パターンをパース

```lua
local function get_ssh_host(pane)
    local cwd = pane:get_current_working_dir()
    if cwd then
        local h = cwd.host
        if h and h ~= '' and h ~= 'localhost' then return h end
    end
    local title = pane:get_title()
    local h = title:match('@([%w%.%-]+)')
    if h and h ~= 'localhost' then return h end
    return nil
end
```

#### 追加する関数: `maybe_fetch_remote_cache(pane)`

60 秒スロットル付きで、SSH 先が検出された場合のみ非同期 SSH コピーを実行。

```lua
local CACHE_WIN = 'C:/Users/zeki1/.claude/status_cache.json'
local CACHE_WSL = '/mnt/c/Users/zeki1/.claude/status_cache.json'
local CACHE_TMP = '/mnt/c/Users/zeki1/.claude/status_cache.tmp'

local function maybe_fetch_remote_cache(pane)
    local now = os.time()
    if wezterm.GLOBAL.ssh_last_fetch and (now - wezterm.GLOBAL.ssh_last_fetch) < 60 then return end
    wezterm.GLOBAL.ssh_last_fetch = now

    local host = get_ssh_host(pane)
    if not host then return end

    -- ホスト名をサニタイズ（英数字 / . / - のみ許可）
    if not host:match('^[%w%.%-]+$') then return end

    -- WSL 経由で SSH を非同期実行 (& でバックグラウンド)
    local cmd = string.format(
        'wsl.exe -e sh -c "ssh -o ConnectTimeout=5 -o BatchMode=yes %s '
        .. "\\'cat ~/.claude/status_cache.json\\' "
        .. '> %s 2>/dev/null && mv %s %s &"',
        host, CACHE_TMP, CACHE_TMP, CACHE_WSL
    )
    os.execute(cmd)
end
```

#### `update-status` 内への組み込み

`window:set_left_status(...)` の直前に `maybe_fetch_remote_cache(pane)` を呼ぶ。

---

### 2. リモートサーバー側 `~/.claude/settings.json` (手動設定・ユーザー作業)

各 SSH 先のサーバーで以下を設定する（WSL と同じ）:

```json
{
  "statusLine": {
    "type": "command",
    "command": "tee ~/.claude/status_cache.json"
  }
}
```

---

## 前提条件

| 条件          | 説明                                                                                                               |
| ------------- | ------------------------------------------------------------------------------------------------------------------ |
| OSC 7         | リモートシェルが OSC 7 を送ること（Fish はデフォルト対応）。未設定の場合はペインタイトルのパターンにフォールバック |
| WSL           | `wsl.exe` が Windows PATH にある（WSL インストール済みなら自動）                                                   |
| SSH BatchMode | リモートへの SSH キー認証が設定済みであること（パスワード入力が発生しないこと）                                    |

---

## 動作の詳細

- **SSH 先以外のペイン**: `get_ssh_host` が nil を返すため SSH コピーはスキップ
- **SSH 切断後**: キャッシュファイルは最後の値を保持（古いデータが表示され続ける）
- **WSL → SSH → WSL 切り替え**: ペイン変更時に次の 60 秒ティックで検出し更新
- **SSH 失敗時**: `2>/dev/null` で抑制、`mv` が実行されないためキャッシュは変更されない
- **ブロッキング**: `wsl.exe -e sh -c "... &"` は sh が即座に exit するため `os.execute` の遅延は ~50-150ms（60 秒に 1 回）

---

## 検証方法

1. リモートサーバーに SSH し Claude Code を起動してメッセージを送る
2. WezTerm 右ステータスに `│ 5h ◔ N%  7d ○ M%` が表示されること
3. SSH を切断し WSL に戻ると、次回 Claude Code 使用時に更新されること
