# Plan: README に cwd / tabs の動作を追記

## Context

`workspace.json` の `cwd` と `tabs` フィールドは、接続タイプ（ローカル / WSL / SSH）によって
動作が異なるが、README にはその詳細が記載されていない。
またファイルパスの記述が実態（`workspace.json`）と一致していない箇所が複数ある。

## 変更対象

- `/mnt/c/Users/zeki1/.config/wezterm/README.md`

## 変更内容

### 1. ファイルパスの修正（3 箇所）

README 内で `~/.config/wezterm/projects/projects.json` と記述されている箇所を
`~/.config/wezterm/workspace.json` に修正する。

- L15: ファイル構成ブロック内の `projects/projects.json`
- L92: 「`~/.config/wezterm/projects/projects.json` からプロジェクト定義を読み込む」
- L97: 「`~/.config/wezterm/projects/projects.json` にプロジェクトを JSON 配列で記述する」

### 2. フィールド説明表の更新

L131 の `tabs` フィールドの説明を以下に更新:

```
| `tabs` | 起動時タブ定義の配列。各要素に `cmd` を指定可。詳細は後述 |
```

### 3. cwd / tabs の動作詳細セクションを追加

フィールド説明表の直後（`wsl_distro の調べ方` の前）に新しいサブセクションを追加:

```markdown
#### cwd と tabs の動作詳細

接続タイプによって `cwd` と `tabs[].cmd` の適用方法が異なる。

**ローカル / WSL**

- **1 タブ目**: `SwitchToWorkspace` の `spawn.cwd` に渡され、ワークスペース起動時のカレントディレクトリになる
- **追加タブ（2 番目以降）**: `mux_win:spawn_tab()` でタブを開いた後、`pane:send_text('cd <cwd>\n')` でディレクトリを移動する（テキスト送信）
- **`tabs[].cmd`**: `pane:send_text('<cmd>\n')` でコマンドを実行する（0.3 秒後に非同期実行）

**SSH**

- `cwd` と `cmd` は `ssh` コマンドに直接埋め込まれる:
```

ssh -t <host> 'cd <cwd> && <cmd> ; $SHELL -l'

```
- 追加タブも同様に個別の `ssh -t` コマンドとして起動する

**`{}` (空オブジェクト)**

`cmd` を省略したタブ。ローカル/WSL では `cd <cwd>` のみ実行、SSH ではシェルのみ起動する。

**`~` の展開**

`cwd` の先頭が `~` の場合、WezTerm のホームディレクトリに展開される。SSH / WSL では絶対パスを推奨。
```

## 確認方法

README.md をテキストエディタで開き、以下を目視確認する:

1. ファイルパスがすべて `workspace.json` になっている
2. `cwd と tabs の動作詳細` セクションが追加されている
3. 表のレイアウトが崩れていない
