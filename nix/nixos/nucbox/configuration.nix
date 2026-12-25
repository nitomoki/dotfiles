# NucBox（tomoki-NucBox-G10）の NixOS の設定。入れ方と、入れたあとに手で行う設定は
# doc/nixos-nucbox.md にある。
{
  lib,
  pkgs,
  ...
}:
{
  imports = [
    ./hardware-configuration.nix
    ./sudo-approve
  ];

  virtualisation.vmVariant.imports = [ ./vm.nix ];

  # 初めて入れたときの版から変えない。データの置き場所や形式の互換に使われる。
  system.stateVersion = "26.11";

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 30d";
  };
  nix.optimise.automatic = true;

  nixpkgs.config.allowUnfreePredicate =
    pkg:
    builtins.elem (lib.getName pkg) [
      "steam"
      "steam-unwrapped"
    ];

  # --- 起動 ---
  boot.loader.systemd-boot = {
    enable = true;
    # カーネルと initrd は ESP（1GiB）に世代ごとに置かれるので、世代を増やしすぎると溢れる。
    configurationLimit = 10;
  };
  boot.loader.efi.canTouchEfiVariables = true;

  # --- ネットワーク ---
  # Makefile の MACHINE と ~/.claude/CLAUDE.md の判定がこの名前で NucBox を見分ける。
  networking.hostName = "tomoki-NucBox-G10";
  networking.networkmanager.enable = true;
  # 自分自身を nucbox の名前でも引けるようにする。NixOS がホスト名に割り当てるループバックの
  # アドレスに足す（LAN の IP はこの公開リポジトリに書かない）。mkAfter なのは、行の先頭の
  # 名前がそのアドレスの正式名になり、hostname --fqdn が nucbox を返すようになるため。
  networking.hosts."127.0.0.2" = lib.mkAfter [ "nucbox" ];
  services.avahi = {
    enable = true;
    nssmdns4 = true;
  };
  # resolvconf は resolv.conf を書き換えるたびに nscd を再起動する。起動直後は NetworkManager や
  # tailscaled の書き換えが続き、systemd の既定の上限（10 秒に 5 回）を超えて nscd が
  # 止まったままになるので、上限を外す。
  systemd.services.nscd.startLimitIntervalSec = 0;

  # --- 言語と入力 ---
  time.timeZone = "Asia/Tokyo";
  i18n.defaultLocale = "ja_JP.UTF-8";
  services.xserver.xkb = {
    layout = "jp";
    model = "pc105";
  };
  console.keyMap = "jp106";
  i18n.inputMethod = {
    enable = true;
    type = "ibus";
    ibus.engines = [ pkgs.ibus-engines.mozc ];
  };
  fonts.packages = with pkgs; [
    noto-fonts
    noto-fonts-cjk-sans
    noto-fonts-cjk-serif
    noto-fonts-color-emoji
  ];

  # --- ユーザー ---
  users.users.tomoki = {
    isNormalUser = true;
    # 下の user-1000.slice のメモリ上限はこの番号に付く。
    uid = 1000;
    extraGroups = [
      "wheel"
      "networkmanager"
      "kvm"
    ];
    shell = pkgs.zsh;
    # moshi-hook（ユーザーの systemd サービス）を、ログインしていなくても動かすため。
    linger = true;
  };

  # ログインシェルにするには /etc/shells に載せる必要があり、それにはこれが要る。
  # 補完とプロンプトは ~/.zshrc（sheldon）が組むので、/etc/zshrc では何もしない。
  # NixOS の既定のままだと compinit が 2 回走って起動が遅くなる。
  programs.zsh = {
    enable = true;
    enableCompletion = false;
    enableGlobalCompInit = false;
    promptInit = "";
  };

  # --- デスクトップと RDP ---
  services.displayManager.gdm.enable = true;
  services.desktopManager.gnome.enable = true;

  # 自動ログインはしない。ローカルのセッションが seat0 を占有し、RDP の Remote Login
  # （GDM 経由で新しいセッションを作る）が「ローカルセッションが実行中」で失敗する。
  services.displayManager.autoLogin.enable = false;

  # Remote Login（ログインしていなくても RDP で GDM の画面から入れる）のシステムデーモン。
  # NixOS のモジュールはユニットを置くだけで有効化はしない。資格情報と TLS 証明書は
  # grdctl --system で別に設定する（doc/nixos-nucbox.md）。
  services.gnome.gnome-remote-desktop.enable = true;
  systemd.services.gnome-remote-desktop.wantedBy = [ "graphical.target" ];

  # --- 眠らせない ---
  # NucBox はリモートから使うので、眠ると ssh も RDP も届かなくなる。GNOME の既定は
  # ログイン画面（GDM）もユーザーのセッションも、AC 接続中でも一定時間でサスペンドする
  # （Ubuntu は gschema の override でこれを止めている）。両方を止め、systemd でも受け付けない。
  services.displayManager.gdm.autoSuspend = false;
  programs.dconf.profiles.user.databases = [
    {
      settings."org/gnome/settings-daemon/plugins/power" = {
        sleep-inactive-ac-type = "nothing";
        sleep-inactive-ac-timeout = lib.gvariant.mkInt32 0;
      };
    }
  ];
  systemd.sleep.settings.Sleep = {
    AllowSuspend = "no";
    AllowHibernation = "no";
    AllowHybridSleep = "no";
    AllowSuspendThenHibernate = "no";
  };

  # home-manager の反映は、起動時にログインより前の一時的な D-Bus の中で走る。そこで gvfsd が
  # 起動すると gvfsd-fuse が落ち、~/.gvfs に壊れたマウントが残って df や rsync がエラーになる。
  # デスクトップのセッションの gvfs には影響しない。
  systemd.services.home-manager-tomoki.environment.GVFS_DISABLE_FUSE = "1";

  # --- メモリとログ ---
  # ユーザー側のプロセスが暴走して RAM と swap を使い切ると、tailscaled などが動けなく
  # なり外から入れなくなる。user-1000.slice を絞ってシステム側を守る。MemorySwapMax が
  # 無いと超過分が swap に逃げ、いつまでも kill されない。
  # user-1000.slice は logind が作るユニットなので、ファイルを置き換えず drop-in で足す。
  systemd.slices."user-1000" = {
    overrideStrategy = "asDropin";
    sliceConfig = {
      MemoryHigh = "15G";
      MemoryMax = "17G";
      MemorySwapMax = "4G";
    };
  };
  # systemd-oomd はプロセスではなく cgroup ごと kill し、user.slice が選ばれると
  # デスクトップと ssh のセッションがまとめて落ちる。上の上限による kill に任せる。
  systemd.oomd.enable = false;

  services.journald.settings.Journal = {
    SystemMaxUse = "1G";
    SystemMaxFileSize = "128M";
  };

  # プリンタは使わない。
  services.printing.enable = false;

  # --- リモートアクセス ---
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      X11Forwarding = true;
      ClientAliveInterval = 60;
      ClientAliveCountMax = 3;
    };
  };
  services.tailscale = {
    enable = true;
    openFirewall = true;
  };
  # WezTerm からの接続は et（IME の切り替えに使う OSC 1337 を素通しする）。
  services.eternal-terminal.enable = true;
  networking.firewall = {
    # tailnet の中からは全部のポートに届くようにする（Ubuntu ではファイアウォールが無効）。
    trustedInterfaces = [ "tailscale0" ];
    allowedTCPPorts = [
      3389 # RDP
      2022 # et
    ];
    # mosh。mosh 本体は home-manager で入れる私用フォークを使うので、programs.mosh は
    # 使わない（OS 側にも mosh-server が入り、どちらが起動するかが PATH 次第になる）。
    allowedUDPPortRanges = [
      {
        from = 60000;
        to = 61000;
      }
    ];
  };

  # --- sudo の生体認証 ---
  # 操作中のデバイスで承認する。承認できないときはパスワードになる（doc/nucbox-sudo-approve.md）。
  # publicKeys は公開鍵なので、公開リポジトリに置いてよい。
  services.sudo-approve = {
    enable = true;
    user = "tomoki";
    devices = [
      {
        name = "mac";
        tailscale = "macbook-air";
        publicKeys = [
          "BHbx/CrHaM+6LJePBImIh+qGsu1H4jTsV9IdMUkA5b1CZVV+G+5EjCMPUpYsYuf1nGTwkw66XgARyqsswzysgMs="
        ];
      }
      {
        name = "iphone";
        tailscale = "iphone182";
        push = true;
        publicKeys = [
          "BDLB9MNunNYJk3eA39rJspgn9Ceb8mOI6ZUpH0kQ9CcxKwCnKj1SgPNq/IycyRWbbDKobjWAlv9xaY7ZanSBN0Q="
        ];
      }
    ];
    # どちらも識別子で、秘密ではない。秘密鍵は NucBox の /etc/credstore に手で置く。
    apns = {
      keyId = "7C7BVSG5V6";
      teamId = "6J4T9BSL45";
      topic = "com.nitomoki.SudoApprove";
    };
  };

  # --- Nix の外で作られたプログラム ---
  # ~/.local/bin の claude・uv や、uv が入れる Python の wheel は
  # /lib64/ld-linux-x86-64.so.2 と FHS のライブラリを前提にした動的リンクのバイナリ。
  programs.nix-ld.enable = true;
  # /bin/bash のような固定のパスを、PATH から解決して見せる。
  # claude/settings.dotfiles.json の CLAUDE_CODE_SHELL、Makefile の SHELL、
  # etc/*.sh の shebang がこの形で書いてある。
  # ls には出てこないが、存在の確認と実行はできる。
  services.envfs.enable = true;
  # make が SHELL の /bin/bash を起動するときは PATH からの解決が効かず、見つからない扱いになる。
  # PATH に頼らない予備の置き場所（既定では sh と env だけ）に bash を足す。
  services.envfs.extraFallbackPathCommands = ''
    ln -s ${lib.getExe pkgs.bash} $out/bash
  '';

  # --- アプリ ---
  programs.steam.enable = true;
  programs.firefox.enable = true;

  # 共通の CLI ツールは nix/home.nix（home-manager）で入れる。ここは OS 側に要るもの。
  environment.systemPackages = with pkgs; [
    # Claude の hook など標準ライブラリだけのスクリプト用
    python3
    perl
    perlPackages.Appcpanminus
    ruby
    # make setup と flake の取得に要る
    curl
    git
    gnumake
    # C/C++ のビルド。NixOS では FHS の場所にヘッダやライブラリが無いので、ライブラリに
    # リンクするもの（mosh のフォーク、WezTerm など）は `nix develop nixpkgs#mosh` のように
    # パッケージのビルド環境に入ってビルドする。
    (lib.hiPrio gcc) # clang と cc / c++ の名前がぶつかるので gcc を優先する
    clang
    pkg-config
    autoconf
    automake
    libtool
    gettext
    ninja
    # Claude Code のサンドボックス
    bubblewrap
    socat

    ffmpeg
    fluidsynth
    soundfont-fluid
    xvfb-run
    glow
    htop
    micro
    nmap

    chromium
    wezterm
    mozc # mozc-utils-gui（辞書ツール）に当たるもの

    # Ubuntu で使っていた dock・トレイ・タイル配置に当たる GNOME 拡張。有効にするのは
    # 入れたあと「拡張機能」アプリから（doc/nixos-nucbox.md）。
    gnomeExtensions.dash-to-dock
    gnomeExtensions.appindicator
    gnomeExtensions.tiling-assistant
  ];
}
