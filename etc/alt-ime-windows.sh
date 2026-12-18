#!/usr/bin/env bash
# WSL2 から Windows 用の alt-ime.exe をビルドし、%LOCALAPPDATA%\Programs\alt-ime に置く。
set -euo pipefail

src_dir=$(cd "$(dirname "$0")/../windows/alt-ime" && pwd)
# Visual Studio や .NET SDK を入れずに済むよう、Windows に最初から入っている
# .NET Framework 4 のコンパイラを使う。C# 5 までしか通らない。
csc=/mnt/c/Windows/Microsoft.NET/Framework64/v4.0.30319/csc.exe

if [ ! -x "$csc" ]; then
	echo "csc.exe が見つからない: $csc（WSL2 から実行する）" >&2
	exit 1
fi

win_env() {
	# cmd.exe は WSL 側のディレクトリ（UNC パス）で起動すると警告を出すので、C: から呼ぶ。
	(cd /mnt/c && cmd.exe /c "echo %$1%" 2>/dev/null | tr -d '\r')
}

dest_win="$(win_env LOCALAPPDATA)\\Programs\\alt-ime"
build_win="$(win_env TEMP)\\alt-ime-build"
dest=$(wslpath -u "$dest_win")
build=$(wslpath -u "$build_win")

mkdir -p "$build" "$dest"
# 動いている exe は上書きできないので、先に別の場所でビルドし、成功してから差し替える。
(cd "$build" && "$csc" /nologo /optimize+ /target:winexe \
	/out:alt-ime.exe "$(wslpath -w "$src_dir/AltIme.cs")")

running=no
if (cd /mnt/c && tasklist.exe /FI "IMAGENAME eq alt-ime.exe" /NH 2>/dev/null) | rg -q alt-ime.exe; then
	running=yes
	(cd /mnt/c && taskkill.exe /IM alt-ime.exe /F >/dev/null)
	sleep 1
fi

cp -v "$build/alt-ime.exe" "$dest/alt-ime.exe"
rm -rf "$build"

# ログイン時に起動させる。管理者権限の要らない、ユーザーごとのスタートアップフォルダに
# ショートカットを置く（レジストリの Run キーやタスクスケジューラより消し方が分かりやすい）。
(cd /mnt/c && powershell.exe -NoProfile -Command "
	\$lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'alt-ime.lnk'
	\$s = (New-Object -ComObject WScript.Shell).CreateShortcut(\$lnk)
	\$s.TargetPath = '$dest_win\\alt-ime.exe'
	\$s.WorkingDirectory = '$dest_win'
	\$s.Save()
")
echo "スタートアップに登録した: alt-ime.lnk"

if [ "$running" = yes ]; then
	(cd /mnt/c && powershell.exe -NoProfile -Command "Start-Process '$dest_win\\alt-ime.exe'")
	echo "alt-ime.exe を起動し直した"
fi
