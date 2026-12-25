# NucBox の sudo を生体認証で承認する

NucBox で `sudo` を打つと、そのとき操作しているデバイス（Mac なら Touch ID、iPhone なら Face ID）に
承認を求める。承認できないときは、これまでどおりパスワードを聞く。

## 仕組み

```
sudo → pam_exec → sudo-approve helper（root）
                    │ 最後に操作したデバイスを判定し、要求を作る
                    ▼ Unix ソケット（root だけが触れる）
                  sudo-approve serve（一般権限、tailnet の 7373 番）
                    ├─ Mac:    常駐コマンドが待ち受けている → Touch ID で署名
                    └─ iPhone: APNs で通知 → タップ → Face ID で署名
                    ▼
                  helper が署名を検証 → 通れば sudo が通る
```

- NucBox 側は `nix/nixos/nucbox/sudo-approve/`。Mac と iPhone 側は、このリポジトリの外の
  `~/app/SudoApprove`（Mac にだけある）。
- 署名の検証は、sudo ごとに起動する root の helper だけが行う。serve が乗っ取られても承認は偽造できない。
- デバイスの判定は要求の送り先を決めるためだけに使う。tmux の中では最後に操作したクライアント、
  外では SSH の接続元で決める。Windows / WSL2 や手元の画面など、登録していない所からはパスワードになる。
- 署名の対象は、毎回異なる値・コマンド・ホスト名・期限を含む。時間切れは 45 秒。
- 待っている間に Enter か Ctrl-C を押すと、すぐにパスワード入力へ切り替わる。
- `sudo -n` は承認を求めずに失敗する。
- 端末を持たない sudo（Claude Code など）も承認の対象。**表示されたコマンドを読んでから承認する。**
  スクリプトを渡す sudo では、画面に出るのはスクリプトの名前だけで中身は出ない。

## デバイスの登録

公開鍵を `configuration.nix` の `services.sudo-approve.devices` に書き、`make switch` する。
鍵は Secure Enclave の中にあり、指紋や顔の登録を変えると使えなくなる。そのときは作り直して差し替える。

- Mac: `~/app/SudoApprove/install-mac.sh` を実行すると公開鍵が表示される。
  作り直すときは `~/.local/bin/sudo-approve-mac enroll --force`。
- iPhone: アプリの「設定」で鍵を作り、公開鍵を共有する。

## iPhone への通知（APNs）

1. Apple Developer の Keys で、Apple Push Notifications service を有効にした鍵を作り、`.p8` を保存する。
2. NucBox の `/etc/credstore/sudo-approve.apns-p8` に置く。秘密鍵なのでリポジトリには入れない。

   ```bash
   sudo install -d -m 0700 /etc/credstore
   sudo install -m 0600 AuthKey_XXXXXXXXXX.p8 /etc/credstore/sudo-approve.apns-p8
   ```

3. `services.sudo-approve.apns` の `keyId` と `teamId` を書いて `make switch` する。
4. iPhone でアプリを一度開く。通知の宛先が NucBox に登録される。

送る通知は Apple のサーバーを通るので、コマンドは載せていない。iPhone のアプリの拡張が tailnet 経由で
取得し、表示する直前に書き足す。通知でコマンドの全文を読めるときは、タップするとすぐ Face ID になる。
長いコマンドと端末を持たない sudo では、アプリの画面で「承認」を押す。

ロック中の画面にコマンドを出したくないときは、iPhone の「設定」→「通知」→「sudo承認」の
プレビューを「ロックされていないときのみ」にする。

通知を設定していなくても、
アプリを開いている間は承認できる。

## 確かめ方

```bash
# PAM への組み込みを VM の中で試す（NucBox で実行する）
nix build -L --no-link .#checks.x86_64-linux.sudo-approve
# 単体テスト
cd nix/nixos/nucbox/sudo-approve && nix shell nixpkgs#go -c go test ./...
# 実機
sudo -k; sudo true
journalctl -u sudo-approve
```

PAM を変える `make switch` の前には、別の端末で `sudo -s` を開いたままにしておく。sudo が
通らなくなったら、その端末で `nixos-rebuild switch --rollback` を実行する。
