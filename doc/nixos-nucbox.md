# NucBox を NixOS にする

設定は `nix/nixos/nucbox/`、入口は flake の `nixosConfigurations.nucbox`。home-manager は
NixOS の中で動く（`nix/home.nix` をそのまま使う）。

## 方針

- Ubuntu の ext4 を縮めて空けた場所に NixOS を入れ、しばらくは両方を残す。困らなければ
  Ubuntu を消して 1 つにまとめる（6 章）。NucBox はまとめ終えていて、起動メニューの Ubuntu の
  項目も設定から外した。もう一度両方を残すなら、`boot.loader.systemd-boot.extraEntries` で
  `EFI/ubuntu/shimx64.efi` を起動する項目を足す。
- 動いている Ubuntu の上にそのまま NixOS を入れる方法（NIXOS_LUSTRATE）は、26.11 の
  マニュアルと起動処理から無くなっている。どのみち USB から起動して作業するので、
  Ubuntu を消さずに残す。
- ホーム、SSH のホスト鍵、Tailscale のノード、RDP の証明書は、NixOS から Ubuntu の
  パーティションを読み取り専用でマウントして写す。
- ホームは丸ごとは写さない。作り直せるもの（キャッシュ、ビルドの成果物、古い Claude Code）と、
  NixOS では動かないもの（Ubuntu の python3 の venv と pip --user）を除く。除くものの一覧は
  `etc/nucbox-migrate.sh excludes` がその場で作る。
- Docker と Obsidian は NixOS には入れず、そのデータ（Docker のイメージとボリューム、
  Obsidian のアプリの設定と obsidian-cli）も移さない。Obsidian の保管庫そのものは
  ホームの中のデータとして写す。`obsidian.service` は Ubuntu でだけ配る。

## VM で試す

実機を触らずに設定を確かめられる。`/dev/kvm` を使うので kvm グループが要る
（`sudo usermod -aG kvm tomoki`）。

```bash
make nixos-vm
NIX_DISK_IMAGE=/tmp/nucbox-vm.qcow2 ./result/bin/run-tomoki-NucBox-G10-vm
```

kvm グループに入ったあとログインし直していないなら、`sg kvm -c '…'` で包んで起動する。

- 窓は出ない。ssh は `127.0.0.1:10022`、RDP は `127.0.0.1:13389`（どちらも外からは届かない）。
- ユーザー tomoki のパスワードは `nixos-vm`（`nix/nixos/nucbox/vm.nix`）。
- RDP の Remote Login を試すには、下の「RDP の Remote Login」と同じ手順を VM の中で行う。
- VM には `~/dotfiles` が無いので home-manager のサービスは失敗する。実機では起きない。

## 1. Ubuntu の上で準備する

1. `~/dotfiles` を master に pull する。インストールは GitHub の master の flake から行い、
   下で使う `etc/nucbox-migrate.sh` も master にある。
2. 片付いていない git リポジトリを洗い出す。

   ```bash
   bash ~/dotfiles/etc/nucbox-migrate.sh check-repos
   ```

   - 「未 push」「変更」「stash」が 0 でないものは、push かコミットをしておく。
   - 「リモートなし」のものは、写す以外に守る手段が無い。下のバックアップに入ることを確かめる。
3. Ubuntu の python3（/usr/bin）で作った venv の中身を記録する。

   ```bash
   bash ~/dotfiles/etc/nucbox-migrate.sh freeze-venvs
   ```

   `~/venv-freeze/` に venv ごとの一覧（venv の場所と Python の版も先頭に書く）ができる。
   NixOS の python3 は版が違い、これらの venv は動かないので写さない。移行後にこの一覧から
   作り直す。Ubuntu の python3 で動かす必要があるので、必ず移行の前に行う。
4. ホームをバックアップする。パーティションの操作に失敗すると戻せない。ホームには SSH の
   秘密鍵や各種のログイン情報があるので、暗号化しないまま外のサービスに上げない。

   外付けディスクに取る場合:

   ```bash
   bash ~/dotfiles/etc/nucbox-migrate.sh excludes > /tmp/nucbox-excludes.txt
   rsync -aHAX --info=progress2 --exclude-from=/tmp/nucbox-excludes.txt ~/ /media/tomoki/<ディスク>/nucbox-home/
   ```

   Google Drive に取る場合は、`rclone config` で gdrive: の上に crypt のリモート（例:
   `gdrive-crypt:`）を作り、そこへ上げる。

   ```bash
   bash ~/dotfiles/etc/nucbox-migrate.sh excludes ~ --rclone > /tmp/nucbox-excludes.rclone
   rclone sync ~/ gdrive-crypt:nucbox-home --filter-from /tmp/nucbox-excludes.rclone --links
   ```

5. NixOS の graphical ISO（GNOME 版、26.11）を nixos.org から取り、USB メモリに書く。
   Windows なら Rufus（DD モード）などで書く。GParted が入っている。

## 2. USB から起動してパーティションを作る

1. NucBox を USB から起動する（起動時のブートメニューで USB を選ぶ）。
2. GParted で `nvme0n1p2`（Ubuntu、ext4）を縮める。使っているのは 90GB ほどなので、
   150GiB 程度にする。縮める前に GParted が fsck をかける。
3. 空いた場所に ext4 のパーティションを作り、ラベルを `nixos` にする。
   `hardware-configuration.nix` はこのラベルで root を探す。
4. ESP（`nvme0n1p1`、1GiB、UUID `7E4D-1222`）は触らない。Ubuntu と共用する。

## 3. インストールする

ISO のターミナルで行う。

```bash
sudo mount /dev/disk/by-label/nixos /mnt
sudo mkdir -p /mnt/boot
sudo mount /dev/disk/by-uuid/7E4D-1222 /mnt/boot

# 生成される設定と hardware-configuration.nix を見比べる（足りないカーネルモジュールが無いか）
sudo nixos-generate-config --root /mnt --show-hardware-config

sudo nixos-install --flake github:nitomoki/dotfiles#nucbox --no-root-passwd
sudo nixos-enter --root /mnt -c 'passwd tomoki'
```

- tomoki のパスワードは Ubuntu と同じにする。GNOME のキーリング（`~/.local/share/keyrings`）は
  ログインのパスワードで暗号化されていて、同じならログイン時に自動で開く。

- flake は GitHub から取る。Ubuntu 側の `~/dotfiles` を指すと、root が tomoki の git
  リポジトリを読むことになり、git の所有者チェックで止まる。ISO は有線の DHCP で
  ネットワークにつながる。
- `nixos-install` は systemd-boot を ESP に入れ、起動順の先頭にする。Ubuntu の GRUB は
  `EFI/ubuntu` に残り、systemd-boot の「Ubuntu」から起動できる。
- root にはパスワードを付けない。管理者の操作は tomoki の sudo（wheel）で行う。

`sudo umount -R /mnt` で取り外してから再起動し、USB を抜いて NixOS に入る。この時点では
RDP が使えず、ssh もパスワードでは入れない（鍵だけを受け付け、`authorized_keys` はホームと
一緒に写す）ので、ホームを写すまでは画面とキーボードをつないで作業する。

### Ubuntu が先に起動するとき

NucBox の UEFI は、`efibootmgr -o` で NixOS を先頭にしても、起動のたびに Ubuntu の登録を
先頭へ戻すことがある。並べ替えるだけでは直らないので、Ubuntu の登録を消す。Ubuntu 本体と
ESP の `EFI/ubuntu` は残り、systemd-boot の「Ubuntu」から起動できる。

番号は環境で変わるので、先に `sudo efibootmgr` で確かめる。NixOS には入れていないので、
`sudo nix shell nixpkgs#efibootmgr -c efibootmgr` で動かす。

```bash
sudo efibootmgr -b <Ubuntu の番号> -B
sudo efibootmgr -n <Linux Boot Manager の番号>   # 次の 1 回だけ NixOS を指定する
```

- UEFI は `ubuntu` の登録を作り直すが、Linux Boot Manager の後ろに入り、その次の再起動でも
  順番は保たれた。
- それでも Ubuntu が先になるときは、UEFI の設定画面で起動順の 1 番目を Linux Boot Manager に
  する（試していない）。
- Ubuntu が起動している間に変わったファイルは NixOS には入らない。

## 4. NixOS で Ubuntu から引き継ぐ

```bash
sudo mkdir -p /ubuntu
sudo mount -o ro /dev/nvme0n1p2 /ubuntu
```

### ホーム

```bash
bash /ubuntu/home/tomoki/dotfiles/etc/nucbox-migrate.sh excludes /ubuntu/home/tomoki > /tmp/nucbox-excludes.txt
sudo rsync -aHAX --info=progress2 --chown=tomoki:users \
  --exclude-from=/tmp/nucbox-excludes.txt \
  /ubuntu/home/tomoki/ /home/tomoki/
sudo systemctl restart home-manager-tomoki.service
```

- 除くもの（`excludes` の出力にコメント付きで並ぶ）:
  - キャッシュとビルドの成果物（`~/.cache`、`node_modules`、cargo の `target`、CMake の
    ビルドディレクトリ、`~/.npm`・`~/.bun`・`~/.cargo/registry`・`~/go/pkg` など）
  - Claude Code の古い版（使っている版だけ写す）
  - Ubuntu の Nix と home-manager の状態、home-manager が張ったリンク（NixOS の
    home-manager が張り直す）
  - Ubuntu の python3 の venv、pip --user のパッケージと `~/.local/bin` のそのスクリプト
  - Ubuntu のパッケージや snap を指すユーザーユニットのリンク、snap のデータ
  - Docker と Obsidian の設定
- `--chown` を付けるのは、Ubuntu ではユーザーのグループが tomoki（1000）、NixOS では
  users（100）で、付けないと名前の無い gid 1000 が残るため。
- home-manager が張るファイルと重なったものは `<名前>.pre-nixos` に退避される。
- zsh のプラグインの置き場所から、グループの書き込み権限を外す。Ubuntu で作ったディレクトリは
  グループから書き込め、NixOS ではそのグループが共用の users になるので、zsh を開くたびに
  compinit が `insecure directories` と聞いてくる。

  ```bash
  chmod -R g-w ~/.local/share/sheldon
  ```

### Firefox のプロファイル

Ubuntu の Firefox は snap で、プロファイルの場所が違う。NixOS の Firefox を一度も起動しない
うちに写す（起動すると空のプロファイルが別の場所にできる）。

```bash
sudo rsync -aHAX --chown=tomoki:users /ubuntu/home/tomoki/snap/firefox/common/.mozilla/ /home/tomoki/.mozilla/
```

保存したパスワードは Firefox 自身が暗号化していて、キーリングに頼らないので、写せば読める。

### Python の venv

Ubuntu で取った `~/venv-freeze/` の一覧から、同じ版の Python（uv が入れる）で作り直す。

```bash
for f in ~/venv-freeze/*.txt; do
  v=$(sed -n 's/^# venv: //p' "$f")
  py=$(sed -n 's/^# python: \([0-9]*\.[0-9]*\).*/\1/p' "$f")
  uv venv --python "$py" "$v" && uv pip install --python "$v/bin/python" -r "$f"
done
```

- C の拡張をソースからビルドするパッケージは、NixOS ではヘッダが見つからずに失敗することが
  ある。そのときは `nix shell` で要るライブラリを足してから入れ直す。
- uv の Python（`~/.local/share/uv/python`）で作った venv は写してあり、nix-ld の上で
  そのまま動く。
- pip --user で入れていたもの（pdfplumber など）は写していない。`uv run --with <パッケージ>`
  で使う。

### そのほか

- GNOME の拡張は Ubuntu のものと名前（UUID）が違うので、有効にし直す。設定は dconf ごと
  写してあるので引き継がれる。

  ```bash
  for u in dash-to-dock@micxgx.gmail.com appindicatorsupport@rgcjonas.gmail.com tiling-assistant@leleat-on-github; do
    gnome-extensions enable "$u"
  done
  ```

- moshi-hook のユーザーユニットの PATH（`~/.config/systemd/user/moshi-hook.service.d/` の
  drop-in）に、`/run/current-system/sw/bin` を足す。OS に入れたコマンド（python3 など）が
  moshi-hook から見えるようにするため。足したら `systemctl --user daemon-reload` と
  `systemctl --user restart moshi-hook`。
- Bluetooth の機器（マウスなど）はペアリングし直す。

### 移さないもの

- Docker のイメージとボリューム（Ubuntu の `/var/lib/docker`）。Ubuntu のパーティションを
  消すと無くなる。
- Obsidian のアプリの設定（`~/.config/obsidian`）と `obsidian-cli`。
- 作り直せるもの。プロジェクトごとに `bun install`・`npm ci`・`cargo build` などで戻す。

### SSH のホスト鍵

接続元の known_hosts を書き換えずに済むよう、Ubuntu の鍵を使う。

```bash
sudo cp -a /ubuntu/etc/ssh/ssh_host_* /etc/ssh/
sudo systemctl restart sshd
```

### Tailscale

状態を写すと、同じノード（名前と tailnet の IP アドレス）のまま使える。Ubuntu と
NixOS は同時には動かないので、同じ状態を両方に置いてよい。

```bash
sudo systemctl stop tailscaled
sudo rm -rf /var/lib/tailscale
sudo cp -a /ubuntu/var/lib/tailscale /var/lib/
sudo systemctl start tailscaled
tailscale status
```

写さない場合は `sudo tailscale up` で新しいノードとして登録する。

### RDP の Remote Login

Ubuntu の証明書を使うと、mstsc の証明書の警告が増えない。RDP のパスワードは
`set-credentials` が標準入力から読む。

```bash
d=/var/lib/gnome-remote-desktop
sudo install -o gnome-remote-desktop -g gnome-remote-desktop -m 644 /ubuntu$d/tls.crt $d/tls.crt
sudo install -o gnome-remote-desktop -g gnome-remote-desktop -m 600 /ubuntu$d/tls.key $d/tls.key
sudo grdctl --system rdp set-tls-cert $d/tls.crt
sudo grdctl --system rdp set-tls-key $d/tls.key
sudo grdctl --system rdp set-credentials tomoki
sudo grdctl --system rdp enable
sudo systemctl restart gnome-remote-desktop
sudo grdctl --system status
```

- `Init TPM credentials failed ... using GKeyFile as fallback` は毎回出るが無害（TPM が無い）。
- 証明書を写さない場合は `nix shell nixpkgs#openssl -c openssl req -x509 ...` で作る。

### Wi-Fi（使うなら）

有線が主なので必須ではない。

```bash
nmcli device wifi connect <SSID> password <PSK>
```

## 5. 動作を確かめる

- `systemctl --failed` が空。
- `systemctl --user status moshi-hook`。PATH の drop-in は `~/.nix-profile/bin` を含むので
  そのまま動く。
- `~/.local/bin/claude --version`（nix-ld で動く）。
- 作り直した venv と、uv の Python の venv で `import` が通る（torch など大きなものも）。
- `systemctl show user-1000.slice -p MemoryHigh -p MemoryMax -p MemorySwapMax`。
- Windows の mstsc と Mac から RDP、WezTerm から et、iPhone の Moshi から mosh。
- GNOME の拡張（dash-to-dock、AppIndicator、Tiling Assistant）は「拡張機能」アプリで有効にする。

設定を変えたら `make switch`（中で `nixos-rebuild switch --sudo` を呼ぶ）。

## 6. Ubuntu を消して NixOS を広げる（しばらく使ってから）

`nvme0n1p2`（Ubuntu）は NixOS の root（`nvme0n1p3`）の手前にあるので、消すだけでは root を
広げられない。GParted で root を動かすと、途中で電源が切れたときに壊れる。代わりに、NixOS を
`nvme0n1p2` へ写し、そちらで起動できてから元を消す。USB からの起動は要らない。

消す前に、Ubuntu のパーティションにしか無いもの（写さなかったもの）で要るものが無いかを
確かめる。

1. `extraEntries` の Ubuntu の項目を消して反映する。ESP の `EFI/ubuntu` と、NVRAM の Ubuntu の
   項目（`efibootmgr -b <番号> -B`）も消す。
2. `nvme0n1p2` を ext4 で作り直す。ラベルは `nixos-new` にする。`nixos` が 2 つあると、どちらが
   root になるか決まらない。
3. root を写す。GNOME とユーザーのセッション（`user-1000.slice`）を止めてからもう一度写し、
   `-n --checksum --itemize-changes` を足して中身を照合する。ssh で入っているとそれも切れるので、
   `systemd-run` で切り離して動かす。

   ```bash
   rsync -aHAXx --numeric-ids --delete --exclude=/var/lib/swapfile --exclude='/tmp/*' \
     --exclude='/var/tmp/*' --exclude=/lost+found --exclude=/mnt/nixos-new / /mnt/nixos-new/
   ```

   - 照合の間は ssh でも入らない。ユーザーのサービスが動いて差が出る。
   - `/var/log` と `/var/lib` の一部、更新時刻だけの差は、動いている限り残る。
4. ラベルを付け替えて再起動する。root はラベルで探すので、設定は変えなくてよい。

   ```bash
   sudo e2label /dev/nvme0n1p3 nixos-old
   sudo e2label /dev/nvme0n1p2 nixos
   ```

5. `findmnt /` が `nvme0n1p2` になったのを確かめてから、元を消して広げる。root を使ったまま
   できる。sfdisk は再読み込みに失敗したと言うが、`partx` で反映される。

   ```bash
   sudo sfdisk --no-reread --force --delete /dev/nvme0n1 3
   echo ', +' | sudo sfdisk --no-reread --force -N 2 /dev/nvme0n1
   sudo partx -d --nr 3 /dev/nvme0n1
   sudo partx -u --nr 2 /dev/nvme0n1
   sudo resize2fs /dev/nvme0n1p2
   ```
