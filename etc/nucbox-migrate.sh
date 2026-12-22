#!/usr/bin/env bash
# NucBox を Ubuntu から NixOS に移すときの補助。使い方は doc/nixos-nucbox.md。
#
#   check-repos  [HOME]              push かコミットが済んでいない git リポジトリと、
#                                    リモートの無いリポジトリを出す
#   freeze-venvs [HOME] [OUT]        OS の python3 で作った venv のパッケージ一覧を OUT
#                                    （既定は HOME/venv-freeze）に書く
#   excludes     [HOME] [--rclone]   ホームを写すときに除くもののフィルタを出す
#                                    （既定は rsync の書式、--rclone で rclone の書式）
#
# HOME は写し元のホーム。NixOS から Ubuntu のパーティションを見るときは
# /ubuntu/home/tomoki のように渡す。
#
# Ubuntu の上でも、grep の無いインストール用の環境でも動くよう、find / awk / sed だけを使う。
set -euo pipefail

# OS の python3（/usr/bin）で作った venv。NixOS の python3 は版が違い、site-packages を読めない。
# uv が入れた Python（~/.local/share/uv/python）の venv は nix-ld の上でそのまま動くので対象外。
is_os_python_venv() {
    awk -F' *= *' '$1 == "home" && $2 ~ /^\/usr\// { found = 1 } END { exit !found }' "$1"
}

check_repos() {
    local root=$1 g r remotes changes unpushed stashes
    # 取り直せる git リポジトリ（プラグインやエディタの拡張）は見ない。
    find "$root" -xdev -maxdepth 5 \
        \( -path "$root/.cache" -o -path "$root/.local/share" -o -path "$root/.claude/plugins" \
        -o -path "$root/.codex" -o -name node_modules \) -prune \
        -o -type d -name .git -print -prune 2>/dev/null | sort | while read -r g; do
        r=${g%/.git}
        remotes=$(git -C "$r" remote | wc -l)
        changes=$(git -C "$r" status --porcelain 2>/dev/null | wc -l)
        # upstream の無いブランチも数えるため、status の ahead ではなく全リモートと比べる。
        unpushed=$(git -C "$r" log --branches --not --remotes --oneline 2>/dev/null | wc -l)
        stashes=$(git -C "$r" stash list 2>/dev/null | wc -l)
        if ((remotes == 0)); then
            printf '%s: リモートなし（コミット %s、変更 %s）\n' "${r#"$root"/}" \
                "$(git -C "$r" rev-list --all --count 2>/dev/null || echo 0)" "$changes"
        elif ((changes + unpushed + stashes > 0)); then
            printf '%s: 未 push %s、変更 %s、stash %s\n' "${r#"$root"/}" "$unpushed" "$changes" "$stashes"
        fi
    done
}

freeze_venvs() {
    local root=$1 out=$2 cfg v name
    mkdir -p "$out"
    find "$root" -xdev -maxdepth 7 \( -path "$root/.cache" -o -name node_modules \) -prune \
        -o -name pyvenv.cfg -print 2>/dev/null | while read -r cfg; do
        is_os_python_venv "$cfg" || continue
        v=$(dirname "$cfg")
        name=$(printf '%s' "${v#"$root"/}" | tr '/' '_')
        {
            printf '# venv: %s\n' "$v"
            awk -F' *= *' '$1 == "version_info" || $1 == "version" { print "# python: " $2; exit }' "$cfg"
            uv pip freeze --python "$v/bin/python"
        } >"$out/$name.txt"
        printf '%s -> %s\n' "$v" "$out/$name.txt"
    done
}

excludes() {
    local root=$1 format=$2
    {
        cat <<'EOF'
# npm -g で入れたもの。下の node_modules の除外より先に置き、中の node_modules を残す。
+ /.local/share/npm-global/**
# 作り直せるもの
- node_modules/
- /.cache/
- /.npm/
- /.bun/
- /.cargo/registry/
- /.cargo/git/
- /go/pkg/
- /.vscode-server/
- /.codex/.tmp/
- /.codex/tmp/
- /.local/share/Trash/
- /.zcompdump*
# Ubuntu の Nix と home-manager の状態。NixOS の /nix/store には無いものを指している
- /.nix-profile
- /.nix-defexpr
- /.local/state/nix/
- /.local/state/home-manager/
# Ubuntu の python3 で pip --user したもの。NixOS の python3 からは読めない（uv run --with に替える）
- /.local/lib/python3*/
# snap のアプリのデータ。Firefox のプロファイルは別に写す
- /snap/
# Docker と Obsidian は移さない（保管庫そのものは写す）
- /.docker/
- /.config/obsidian/
- /.local/bin/obsidian-cli
EOF

        # Claude Code は版ごとに 300MB 以上あり、使っている版だけ写す。
        local current
        current=$(readlink "$root/.local/bin/claude" 2>/dev/null || true)
        if [[ -n $current ]]; then
            printf '+ /.local/share/claude/versions/%s\n' "${current##*/}"
            printf '%s\n' '- /.local/share/claude/versions/*'
        fi

        # CACHEDIR.TAG のあるディレクトリ（cargo の target など）と CMake のビルドディレクトリ。
        # CMake のものは Ubuntu のライブラリにリンクしているので、NixOS ではビルドし直す。
        # uv の venv にも CACHEDIR.TAG があるが、lock の無いプロジェクトは作り直せないので残す。
        find "$root" -xdev \( -path "$root/.cache" -o -name node_modules -o -path "$root/snap" \) -prune \
            -o \( -name CACHEDIR.TAG -o -name CMakeCache.txt \) -type f -print 2>/dev/null |
            while read -r f; do
                if [[ ! -e "$(dirname "$f")/pyvenv.cfg" ]]; then
                    printf -- '- /%s/\n' "$(dirname "${f#"$root"/}")"
                fi
            done

        # home-manager が張ったリンク。NixOS の home-manager が張り直す。
        find "$root" -xdev \( -path "$root/.cache" -o -name node_modules -o -path "$root/snap" \) -prune \
            -o -type l -lname '/nix/store/*' -print 2>/dev/null |
            while read -r l; do
                printf -- '- /%s\n' "${l#"$root"/}"
            done

        # pip --user が ~/.local/bin に置いた、#!/usr/bin/python3 で始まるスクリプト。
        local f head
        for f in "$root"/.local/bin/*; do
            [[ -f $f && ! -L $f ]] || continue
            head=$(head -c 32 "$f" | tr -d '\0')
            if [[ $head == '#!/usr/bin/python'* ]]; then
                printf -- '- /.local/bin/%s\n' "${f##*/}"
            fi
        done

        # Ubuntu のパッケージや snap のユニットを指すユーザーユニットのリンク（/dev/null の mask は残す）。
        find "$root/.config/systemd/user" -type l 2>/dev/null | while read -r l; do
            case $(readlink "$l") in
            /usr/* | /etc/* | /snap/* | /opt/*) printf -- '- /%s\n' "${l#"$root"/}" ;;
            esac
        done

        # OS の python3 で作った venv。freeze-venvs の一覧から作り直す。
        find "$root" -xdev -maxdepth 7 \( -path "$root/.cache" -o -name node_modules \) -prune \
            -o -name pyvenv.cfg -print 2>/dev/null | while read -r cfg; do
            if is_os_python_venv "$cfg"; then
                printf -- '- /%s/\n' "$(dirname "${cfg#"$root"/}")"
            fi
        done
    } | if [[ $format == --rclone ]]; then
        # rclone はディレクトリの中身まで指定しないと除かない。
        sed -e 's#/$#/**#'
    else
        cat
    fi
}

cmd=${1:-}
root=${2:-$HOME}
root=${root%/}
case $cmd in
check-repos) check_repos "$root" ;;
freeze-venvs) freeze_venvs "$root" "${3:-$root/venv-freeze}" ;;
excludes) excludes "$root" "${3:-}" ;;
*)
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
