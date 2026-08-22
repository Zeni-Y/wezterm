# Plan: Show Error When Claude Usage Ring Cannot Display

## Context

WezTerm の status bar に Claude の rate limit ring メーター (`5h ◔ 25%  7d ◕ 60%`) を表示しようとしているが、
現在は何も表示されていない。

**根本原因の特定:**

1. `status_cache.json` に `rate_limits.five_hour` / `rate_limits.seven_day` フィールドが**存在しない**

   - 現在のキャッシュには `context_window`（`used_percentage: null`）しかない
   - `rate_limits` オブジェクト自体が含まれていない

2. 現在の `statusLine` 設定（`npx -y ccstatusline@latest`）はキャッシュファイルを書き込まない

   - `ccstatusline` は Claude Code の UI 内にテキストを出力するツールで、
     `~/.claude/status_cache.json` には書き込まない

3. `appearance.lua:35` で `five` と `seven` が両方 nil のとき `nil` を返し、
   `append_claude_meter` が**無音で**早期リターンするため、何も表示されない

**ユーザーの要求:** 表示できない場合は「表示できない旨」を表示してほしい

## 変更対象ファイル

- `/mnt/c/Users/zeki1/.config/wezterm/appearance.lua`

## 実装計画

### Step 1: `append_claude_meter` にフォールバック表示を追加

`appearance.lua:47` の `if not data then return end` を修正し、
データがない場合も `claude ?` のような表示を出す。

```lua
-- 変更前 (line 47):
    if not data then return end

-- 変更後:
    if not data then
        table.insert(items, { Foreground = { Color = '#5c6370' } })
        table.insert(items, { Text = ' │ ' })
        table.insert(items, { Foreground = { Color = '#666666' } })
        table.insert(items, { Text = 'claude ' })
        table.insert(items, { Foreground = { Color = '#ff6b6b' } })
        table.insert(items, { Text = '?' })
        return
    end
```

これにより、キャッシュが読めない・データがない場合も `│ claude ?` が赤字で表示される。

### Step 2（オプション）: `read_rate_limits` も nil ではなく空テーブルを返すよう検討

現在 `five` と `seven` のどちらかが nil でも表示できる実装になっているので、
両方 nil の場合のみフォールバックを出す現行 `return nil` はそのままでよい。

## 検証

WezTerm を再起動または設定リロード後、status bar の右側に `│ claude ?` が赤字で表示されることを確認。
キャッシュファイルに正しいデータが書き込まれた後は通常の ring メーターが表示される。

## 備考

rate_limits データ（`five_hour`/`seven_day`）をキャッシュに書き込むには、
`statusLine` hook を `statusline.ps1` または `statusline.js` に戻す必要があるが、
それらのスクリプトも Claude Code のセッション JSON に `rate_limits` フィールドが含まれないと
表示できない。これは別タスクとして扱う。
