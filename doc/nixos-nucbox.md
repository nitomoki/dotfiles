# NucBox を NixOS にする

設定は `nix/nixos/nucbox/`、入口は flake の `nixosConfigurations.nucbox`。home-manager は
NixOS の中で動く（`nix/home.nix` をそのまま使う）。

## 方針

- Ubuntu の ext4 を縮めて空けた場所に NixOS を入れ、しばらくは両方を残す。起動メニュー
  （systemd-boot）に Ubuntu の項目を置いてあるので、困ったら戻れる。
- 動いている Ubuntu の上にそのまま NixOS を入れる方法（NIXOS_LUSTRATE）は、26.11 の
  マニュアルと起動処理から無くなっている。どのみち USB から起動して作業するので、
  Ubuntu を消さずに残す。
- ホーム、SSH のホスト鍵、Tailscale のノード、RDP の証明書は、NixOS から Ubuntu の
  パーティションを読み取り専用でマウントして写す。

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

1. NixOS の設定が master に入っていることを確かめる。インストールは GitHub の master の
   flake から行う。
2. ホームをバックアップする。パーティションの操作に失敗すると戻せない。
   - 例: `rclone sync ~/ gdrive:nucbox-home --exclude '.cache/**' --exclude '.local/share/Trash/**'`
3. NixOS の graphical ISO（GNOME 版、26.11）を nixos.org から取り、USB メモリに書く。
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

- flake は GitHub から取る。Ubuntu 側の `~/dotfiles` を指すと、root が tomoki の git
  リポジトリを読むことになり、git の所有者チェックで止まる。ISO は有線の DHCP で
  ネットワークにつながる。
- `nixos-install` は systemd-boot を ESP に入れ、起動順の先頭にする。Ubuntu の GRUB は
  `EFI/ubuntu` に残り、systemd-boot の「Ubuntu」から起動できる。
- root にはパスワードを付けない。管理者の操作は tomoki の sudo（wheel）で行う。

再起動して NixOS に入る。この時点では RDP が使えないので、画面とキーボードをつなぐか、
同じ LAN から ssh（パスワード）で入る。

## 4. NixOS で Ubuntu から引き継ぐ

```bash
sudo mkdir -p /ubuntu
sudo mount -o ro /dev/nvme0n1p2 /ubuntu
```

### ホーム

Nix のプロファイルは Ubuntu の `/nix/store` を指していて、NixOS には無い。写すと
home-manager がそれを更新しようとして失敗するので、除いて写す。

```bash
sudo rsync -aHAX --info=progress2 \
  --exclude '/.cache/' \
  --exclude '/.nix-profile' --exclude '/.nix-defexpr' \
  --exclude '/.local/state/nix/' --exclude '/.local/state/home-manager/' \
  /ubuntu/home/tomoki/ /home/tomoki/
sudo systemctl restart home-manager-tomoki.service
```

home-manager が張るファイルと重なったものは `<名前>.pre-nixos` に退避される。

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
- `systemctl show user-1000.slice -p MemoryHigh -p MemoryMax -p MemorySwapMax`。
- Windows の mstsc と Mac から RDP、WezTerm から et、iPhone の Moshi から mosh。
- GNOME の拡張（dash-to-dock、AppIndicator、Tiling Assistant）は「拡張機能」アプリで有効にする。

設定を変えたら `make switch`（中で `nixos-rebuild switch --sudo` を呼ぶ）。

## 6. Ubuntu を消す（しばらく使ってから）

- `configuration.nix` の `boot.loader.systemd-boot.extraEntries."ubuntu.conf"` を消す。
- ESP の `EFI/ubuntu` を消し、NVRAM の Ubuntu の項目を `efibootmgr` で消す。
- `nvme0n1p2` は NixOS の root の手前にあるので、root を広げるには GParted で動かす必要が
  ある。動かさずに別のマウント先（データ置き場など）として使ってもよい。
