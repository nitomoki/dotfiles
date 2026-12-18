---
name: moshi-update
description: moshi-hook（Moshi の CLI + 常駐デーモン）を最新リリースに更新する。「moshi をアップデートして」「moshi-hook のバージョンを上げたい」「Moshi の通知が来ない / デーモンが古いかも」「moshi のバージョン確認」等で使う。バージョン確認 → 更新 → デーモン再起動 → 検証 → hook 設定の dotfiles 同期まで。
---

# moshi-hook のアップデート

Moshi は「iPhone アプリ」と「PC 側の moshi-hook」の2つで構成される。**このスキルが扱うのは PC 側の moshi-hook だけ**。
iPhone アプリ本体の更新は App Store から行う（このスキルの範囲外）。

## 前提の確認

```sh
hostname                  # どのマシンか（tomoki-NucBox-G10 = NucBox）
command -v moshi moshi-hook
```

- `~/.local/bin/moshi` は `moshi-hook` への symlink。どちらを叩いても同じバイナリ。
- 単一の静的リンク Go バイナリ。`~/.local/bin/` 配下なので **sudo は不要**。
- ペアリング情報は `~/.local/state/moshi/secrets.json`、設定は `~/.config/moshi/config.toml` に永続化される。更新で消えないので **再ペアリングは不要**。
- v0.4 系では `moshi-hook doctor` がホスト全体の健全性チェック（デーモン・gateway・tmux/herdr・agent hook・ペアリング）を担う。hook の状態は `status` ではなく `doctor` で見る（手順 4）。

## 手順

0.4.26 → v0.4.38 の更新（2026-10-27）では、手順 1〜4 がこのとおりに通った。

### 1. 現在版と最新版を比較

```sh
moshi-hook version
curl -fsS https://cdn.getmoshi.app/hook/latest/version.txt
```

同じなら更新不要。ここで打ち止めにしてよい。

### 2. 更新

```sh
moshi update
```

- `moshi update` は `moshi-hook update` のこと。tar.gz を落として `~/.local/bin/moshi-hook` を置き換える。
- 特定バージョンを入れる／切り戻す場合は `moshi update --version v0.2.78`。

### 3. デーモンを再起動する（Linux では必須）

更新はバイナリを置き換えるだけで、**常駐中のデーモンは古いプロセスのまま動き続ける**。
v0.4 系では `moshi update` の出力末尾にも `The moshi-hook daemon is running. Restart it to use the updated binary.` と出る。

```sh
moshi-hook service restart
```

- `restart` は v0.4 系で追加された（`install` / `restart` / `status` / `uninstall`）。出力は `Restarted moshi-hook.service`。
- **ユニットファイルは再生成されない**（v0.4.18 で実行前後を比較し、内容も mtime も不変だった・2026-10-07）。
- 0.3.x には `restart` が無い（切り戻した場合など）。そのときは systemd を直接叩く: `systemctl --user restart moshi-hook.service`。v0.4 系でもこちらで同じように再起動できる。

ユニットは `~/.config/systemd/user/moshi-hook.service`（`moshi-hook service install` が生成したもの。dotfiles 管理外）。
サービス化していないマシンで手動起動している場合は、`pkill -TERM -f 'moshi(-hook)? serve'` してから `moshi serve &` で起こし直す。

### 4. 検証

```sh
moshi-hook version
systemctl --user status moshi-hook.service --no-pager
rg -N 'starting moshi-hook daemon' ~/.local/state/moshi/hook.log | tail -1
moshi-hook status
moshi-hook doctor --json </dev/null \
  | jq -r '.checks[] | "\(.group)\t\(.subject)\t\(.status)\t\(.detail)"'
```

チェックポイント:

- ログ最終行の `version=` が **入れたバージョンと一致**していること（ここが古いままなら再起動できていない）
- `systemctl` が `active (running)`
- `moshi-hook status` が `status: paired`（v0.4 系の `status` には `hooks:` 欄が無い。hook は `doctor` で見る）
- `doctor` の `Host` グループで `daemon` と `gateway` が `ok`（`gateway` の detail に `daemon 0.4.18` のようにデーモンの版も出る）
- `doctor` の `Agents` グループで `claude` と `codex` が `ok` / `hooks current`

`claude` か `codex` が `fail` / `hooks out of date` なら、新しい版で hook の定義やプラグインが変わっている。
`moshi-hook doctor --yes` で入れ直し、`claude` なら手順 5 で dotfiles と突き合わせる。
codex の設定は dotfiles 管理外なので、入れ直すだけでよい。

`codex` の `fail` / `Codex's shared background server is on (daemon_auto_start is on)` は hook とは別件で、
`--yes` でも直らない（v0.4.86 で確認・2026-12-18）。`Multiplexers` の `herdr` の warn のように、
`doctor` は moshi-hook 更新とは別件の問題も並べる。それらはこのスキルの範囲外。

#### doctor の確認は `--json </dev/null` で叩く

- フラグなしの `moshi-hook doctor` は、見つけた問題の修正（fix）を対話で確認してくる。
- **`--json` は確認だけで何も書き換えない。** `</dev/null` で stdin を塞ぎ、対話待ちにならないようにする。
- 修正を当てるときは `moshi-hook doctor --yes`。`claude` の修正の中身は `moshi-hook install --target claude` で、
  下の「Claude 連携の構成」の 4 つを live に書く。

#### Claude 連携の構成（2026-12-18 に採用）

`moshi-hook install --target claude`（`doctor --yes` の修正も同じ）は次の 4 つを書き、doctor の `claude` 判定は
**4 つすべて**を見る。1 つでも欠けると `fail` / `hooks out of date` になる（v0.4.38 で確認・2026-10-27）。

| 書くもの                          | dotfiles での扱い                             |
| --------------------------------- | --------------------------------------------- |
| settings.json の moshi hook       | guarded 形式で持ち、deploy 時に絶対パスへ変換 |
| env.CLAUDE_CODE_PLUGIN_DIRS       | 持たない。deploy 時に足す                     |
| ~/.claude/moshi-plugin/           | 持たない。moshi が管理する実ファイル          |
| ~/.claude/skills/moshi-visuals/   | 持たない。moshi が管理する実ファイル          |

- `moshi-plugin/`: Claude Code が空のプロンプト欄に薄く出す次の入力候補を Moshi の Chat View に転送するプラグイン。
  `register.ts` が `prompt.suggest` / `prompt.edit` に乗り、`moshi-hook claude-hook` を絶対パスで呼ぶ。
  Claude Code が読み込むと `types/` と `tsconfig.json` が足される。
- `moshi-visuals/`: Claude が `~/.moshi/visuals/` に HTML を書き、Moshi チャットに図表を出すスキル。
  `make switch` の掃除はリンク切れの symlink しか消さないので、実ディレクトリのこれは残る。

deploy 時の変換は `nix/home.nix` の `claudeSettings`（home.activation）が行う。

- `~/.local/bin/moshi-hook` が実行できるマシンでは、guarded 形式の hook を
  `'<HOME>/.local/bin/moshi-hook' claude-hook` に書き換える。
- `~/.claude/moshi-plugin` があるマシンでは `env.CLAUDE_CODE_PLUGIN_DIRS` を足す。
- 共有設定に絶対パスを直書きしないのは、ホームの場所がマシンで違い（Mac は `/Users`）、
  moshi の無いマシンでは hook が毎回 exit 127 で失敗するため。

doctor は hook コマンドを install が書く絶対パス形式と**完全一致**で照合する（v0.3.19 以降）。
guarded 形式のままだと、中身が最新でも `fail` / `hooks out of date` になり、iPhone アプリにも更新可能と出る。
このため、moshi-hook を入れたばかりのマシンでは `make switch` を一度かけ直して変換を効かせる。

### 5. hook 定義が変わったときの dotfiles 同期

`moshi-hook install`（`doctor --yes`）は `~/.claude/settings.json` に直接書き込む。
しかし `~/.claude/settings.json` の**正本は `~/dotfiles/claude/settings.dotfiles.json`** で、`make switch` が
共有設定で上書きする（ローカルに残るのは `nix/home.nix` の `claudeLocalKeys` と、上の変換結果だけ）。

→ install で hook の**定義**（イベント・matcher・async など）が増減したときは、dotfiles の `hooks` に取り込む。
怠ると、次の `make switch` で古い定義に巻き戻る。絶対パスへの書き換えだけなら取り込みは要らない。

取り込みは **guarded 形式へ戻した写しを作る → 構造化 diff で実差分を見る → dotfiles の `hooks` を差し替える** の順。
live の `settings.json` は書き換えない（絶対パスのままでよい）。

#### guarded 形式に戻した写しを作る

```sh
S="${TMPDIR:-/tmp}"   # Claude Code はスクラッチパッドを使うこと
GUARD='if [ -x "$HOME/.local/bin/moshi-hook" ]; then exec "$HOME/.local/bin/moshi-hook" claude-hook; fi'

jq --arg g "$GUARD" '
  (.hooks[][].hooks[]
   | select(.command | (contains("moshi-hook") and (startswith("if [") | not)))
   | .command) |= $g
' ~/.claude/settings.json > "$S/settings.guarded.json"
```

#### 差分は構造化して見る

`moshi-hook install` は各イベント配列内のエントリ順を入れ替えるので、素の `diff` は
並び順ノイズだらけになり実差分が埋もれる。`(イベント, matcher, async, timeout, command)` に潰してソートすること。

```sh
flat() { jq -r '.hooks | to_entries[] | .key as $ev | .value[]
  | (.matcher // "*") as $m | .hooks[]
  | "\($ev)\t\($m)\tasync=\(.async)\ttimeout=\(.timeout)\t\(.command)"' "$1" | sort; }

diff <(flat ~/dotfiles/claude/settings.dotfiles.json) <(flat "$S/settings.guarded.json")
```

`flat` は上の5項目しか見ない。他のフィールドも含めて厳密に比べるなら、正規化した `hooks` 全体を diff する。

```sh
norm() { jq -S . "$1" | jq -S '.hooks | map_values(map(.hooks |= sort_by(tojson)) | sort_by(tojson))'; }

diff <(norm ~/dotfiles/claude/settings.dotfiles.json) <(norm "$S/settings.guarded.json")
```

**`jq -S .` を一度通してから `sort_by(tojson)` すること。** jq の `tojson` / `tostring` はキーの挿入順で
文字列化するので、キー順が違うだけの同じエントリが別物としてソートされ、偽の差分が大量に出る
（`-S` は出力時にしか効かないため、同じ jq の中ではなくパイプの前段で通す）。

`hooks` 以外の変化も見ておく。`env.CLAUDE_CODE_PLUGIN_DIRS` 以外に増えたキーがあれば、
`claudeSettings` の変換に足すか dotfiles に持つかを決める。

```sh
diff <(jq -S 'del(.hooks)' ~/dotfiles/claude/settings.dotfiles.json) <(jq -S 'del(.hooks)' ~/.claude/settings.json)
```

実差分があれば dotfiles の `hooks` を差し替えてコミットする。

```sh
jq --slurpfile live "$S/settings.guarded.json" '.hooks = $live[0].hooks' \
   ~/dotfiles/claude/settings.dotfiles.json > "$S/settings.dotfiles.new.json"
python3 -c "import json;json.load(open('$S/settings.dotfiles.new.json'))"   # 壊れていないか確認
command cp -f "$S/settings.dotfiles.new.json" ~/dotfiles/claude/settings.dotfiles.json
```

（`cp` は `cp -i` エイリアスで対話待ちになり無言で中断されるため **`command cp -f`** を使う。）
deny-grep（PreToolUse / Bash）や cc-status.sh の hook が消えていないことを
`git diff` で必ず確認してからコミットし、`make switch` 後に doctor の `claude` が `ok` になることを確かめる。

#### install の中身だけを確かめたいとき（偽 HOME）

live を触らずに新しい版の install が何を書くかを見るには、偽 HOME に install させる。

```sh
FH="$S/fakehome"; mkdir -p "$FH/.claude"
command cp -f ~/.claude/settings.json "$FH/.claude/settings.json"
HOME=$FH XDG_CONFIG_HOME=$FH/.config XDG_STATE_HOME=$FH/.local/state \
  moshi-hook install --target claude </dev/null

find "$FH" -type f   # install が書いたファイル
diff <(jq -S 'del(.hooks)' ~/.claude/settings.json) <(jq -S 'del(.hooks)' "$FH/.claude/settings.json")
```

- 上の手順の `~/.claude/settings.json` を `"$FH/.claude/settings.json"` に読み替えればそのまま比べられる。
- 同じ 3 つの環境変数を付けて `moshi-hook doctor --json </dev/null` を叩くと、偽 HOME に対する判定も見られる。
- `moshi-plugin/register.ts` の moshi-hook のパスは、HOME ではなく実行ファイルの位置から決まる。

## 落とし穴

- **バイナリだけ更新してデーモンを再起動し忘れる**。一番多い。ログの `version=` で必ず確認する。
- **hook 定義の増減を dotfiles へ同期し忘れる**（上記 5）。次の `make switch` で巻き戻る。
- **`claudeSettings` の変換が入っていないブランチから `make switch` する**。hook が guarded 形式に戻り、
  `CLAUDE_CODE_PLUGIN_DIRS` も消えて、doctor の `claude` が `fail` に戻る。
- `moshi-hook set` でブール設定を変えたときも再起動が必要（`scan-ports` は次回の discovery で反映）。
- 更新で挙動が壊れたときは `moshi update --version <直前の版>` で切り戻せる。直前の版はログの `starting moshi-hook daemon` 履歴から辿れる。
