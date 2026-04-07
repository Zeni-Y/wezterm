# Plan: Copy Mode / Search Mode の表示 + README ドキュメント追加

## Context

Copy Mode (`Ctrl+Shift+x`) や Search Mode (`Ctrl+w /`) に入っても画面上に何も表示されず、今どのモードにいるか分からない。
LEADER キーと同様に右ステータスバーにモード名バッジを表示し、ユーザーが現在のモードを把握できるようにする。
また、そのモードの使い方を README に追記する。

## 変更ファイル

- `/mnt/c/Users/zeki1/.config/wezterm/appearance.lua`（モード表示）
- `/mnt/c/Users/zeki1/.config/wezterm/README.md`（ドキュメント）

---

## Step 1: appearance.lua にモードバッジを追加

### 実装方針

`update-status` ハンドラ内で `window:active_key_table()` を使って現在のキーテーブル名を取得する。

- `'copy_mode'` → `COPY` バッジ（青系）を表示
- `'search_mode'` → `SEARCH` バッジ（緑系）を表示
- それ以外 → バッジなし（既存の LEADER バッジは引き続き表示）

### 変更箇所（`appearance.lua` L113〜122）

現在の LEADER バッジ表示ブロックの**直前**に以下を追加する：

```lua
local key_table = window:active_key_table()

if key_table == 'copy_mode' then
    table.insert(right_items, { Foreground = { Color = '#1a1b26' } })
    table.insert(right_items, { Background = { Color = '#7aa2f7' } })
    table.insert(right_items, { Attribute = { Intensity = 'Bold' } })
    table.insert(right_items, { Text = ' COPY ' })
    table.insert(right_items, { Attribute = { Intensity = 'Normal' } })
    table.insert(right_items, { Background = { Color = 'none' } })
elseif key_table == 'search_mode' then
    table.insert(right_items, { Foreground = { Color = '#1a1b26' } })
    table.insert(right_items, { Background = { Color = '#9ece6a' } })
    table.insert(right_items, { Attribute = { Intensity = 'Bold' } })
    table.insert(right_items, { Text = ' SEARCH ' })
    table.insert(right_items, { Attribute = { Intensity = 'Normal' } })
    table.insert(right_items, { Background = { Color = 'none' } })
end
```

色の選択:

- `COPY`: `#7aa2f7`（青、TokyoNight 由来）
- `SEARCH`: `#9ece6a`（緑、TokyoNight 由来）
- Hybrid カラースキームと調和する色味

---

## Step 2: README に使い方を追記

既存の「検索 / 選択」セクションの表の**直下**に、以下の 2 サブセクションを追加する。

### Copy Mode

**起動**: `Ctrl+Shift+x`（Leader キー不要）
起動すると右ステータスバーに `COPY` バッジが表示される。

| キー            | 動作                        |
| --------------- | --------------------------- |
| `h / j / k / l` | カーソル移動（左/下/上/右） |
| `0`             | 行頭へ移動                  |
| `$`             | 行末へ移動                  |
| `^`             | 行頭の非空白文字へ移動      |
| `w / b / e`     | 単語単位で前後に移動        |
| `g`             | バッファ先頭へ              |
| `G`             | バッファ末尾へ              |
| `v`             | 文字選択開始                |
| `V`             | 行選択開始                  |
| `Ctrl+v`        | ブロック選択開始            |
| `y`             | 選択範囲をコピーして終了    |
| `q` / `Escape`  | コピーせずに終了            |

### Search Mode

**起動**: `Ctrl+w /`
起動すると右ステータスバーに `SEARCH` バッジが表示される。
入力した文字列でスクロールバック全体を検索する。

| キー          | 動作                         |
| ------------- | ---------------------------- |
| （文字入力）  | 検索パターンを入力           |
| `Enter`       | 次のマッチへ移動             |
| `Shift+Enter` | 前のマッチへ移動             |
| `Ctrl+r`      | 正規表現 / リテラル切り替え  |
| `Ctrl+u`      | 検索パターンをクリア         |
| `Escape`      | 検索を閉じ、Copy Mode に移行 |

`Escape` で検索バーを閉じると Copy Mode に入り、マッチ位置からキーボードで選択・コピーができる。

---

## 確認方法

1. WezTerm の設定をリロード（`Ctrl+w r`）
2. `Ctrl+Shift+x` で Copy Mode に入り、右ステータスバーに `COPY` バッジが青色で表示されることを確認
3. `q` で抜けてバッジが消えることを確認
4. `Ctrl+w /` で Search Mode に入り、右ステータスバーに `SEARCH` バッジが緑色で表示されることを確認
5. `Escape` で Copy Mode に移行し、バッジが `COPY` に切り替わることを確認
