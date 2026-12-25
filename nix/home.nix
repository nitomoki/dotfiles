{
  config,
  lib,
  pkgs,
  machine,
  ...
}:
let
  inherit (pkgs.stdenv.hostPlatform) isDarwin isLinux;

  # 配るのは ~/dotfiles の実ファイルへのリンク（mkOutOfStoreSymlink）で、store へのコピーではない。
  # nvim の lazy-lock.json のように配布先で書き換わるファイルがあり、編集を
  # switch なしで効かせたいため。
  # そのため switch はどこで実行しても ~/dotfiles を指す（Makefile の switch が
  # worktree からの実行を断るのはこのため）。
  dotfilesDir = "${config.home.homeDirectory}/dotfiles";
  link = rel: config.lib.file.mkOutOfStoreSymlink "${dotfilesDir}/${rel}";

  # 一覧は flake の評価元（git に入っているファイル）から取る。未追跡のファイルは配られない。
  src = ./..;

  # 隠しファイル（.gitkeep など）は配らない。
  children =
    rel:
    builtins.filter (n: !lib.hasPrefix "." n) (builtins.attrNames (builtins.readDir (src + "/${rel}")));

  # rel 直下の各エントリを 1 つずつリンクする。サブディレクトリはディレクトリごとリンクする
  # （.claude/skills/<name> はスキルにファイルを足すたびに switch しなくて済む）。
  # rel そのものをリンクしないのは、~/.config/nvim などにアプリが作るファイルが同居するため。
  linkChildren =
    {
      rel,
      to ? rel,
      exclude ? [ ],
    }:
    lib.listToAttrs (
      map (n: lib.nameValuePair "${to}/${n}" { source = link "${rel}/${n}"; }) (
        lib.subtractLists exclude (children rel)
      )
    );

  homeDotfiles = [
    ".gitignore"
    ".latexmkrc"
    ".nethackrc"
    ".zlogin"
    ".zshenv"
    ".zshrc"
  ];

  # .config/systemd は他アプリのユニットが混ざるので、下の systemdUserFiles で個別に扱う。
  # polybar は X11 前提なので macOS には配らない。
  configDirs = lib.subtractLists ([ "systemd" ] ++ lib.optionals isDarwin [ "polybar" ]) (
    children ".config"
  );

  # 環境別の wezterm 設定は wezterm_env.lua という名前でマシンごとに 1 つだけ配る。
  weztermEnvFiles = [
    "wezterm_mac.lua"
    "wezterm_nucbox.lua"
    "wezterm_windows.lua"
    "wezterm_wsl2.lua"
  ];

  systemdUserFiles = [
    ".config/systemd/user/obsidian.service"
    ".config/systemd/user/graphical-session.target.wants/obsidian.service"
  ];

  # .claude/skills_<machine> はそのマシンにだけ配るスキルで、~/.claude/skills へ合流させる
  # ので、ここでは除く。スキルの説明文は全セッションのコンテキストに載るため、使わない
  # マシンには配らない。
  claudeEntries = children ".claude";
  claudeDirs = builtins.filter (
    n: !lib.hasPrefix "skills_" n && (builtins.readDir (src + "/.claude")).${n} == "directory"
  ) claudeEntries;
  claudeFiles = builtins.filter (
    n: (builtins.readDir (src + "/.claude")).${n} != "directory"
  ) claudeEntries;
  machineSkills = ".claude/skills_${machine}";
  hasMachineSkills = builtins.pathExists (src + "/${machineSkills}");

  # settings.json のマージでローカル側の値を残すキー。model / effortLevel は PC ごと、
  # agentPushNotifEnabled / theme は /config でセッションから切り替えるもので、どれも
  # 配布物には持たない。ここに挙げ忘れたキーは switch のたびに消える。
  claudeLocalKeys = "model, effortLevel, agentPushNotifEnabled, theme";
in
{
  home.stateVersion = "25.05";

  programs.home-manager.enable = true;
  # 既定で入る man-db の man が OS の man を上書きする。
  programs.man.enable = false;

  # ~/.config/nix/nix.conf を生成する。初回の switch はまだこれが無いので、Makefile が
  # --extra-experimental-features を付けて呼ぶ。
  # mkDefault なのは、NixOS の中で動かすと home-manager が OS の nix を同じオプションに入れるため。
  nix.package = lib.mkDefault pkgs.nix;
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  # 共通の CLI ツールとフォント。GUI アプリ、OS に密着したもの（mozc、tailscale、
  # Linux のコンパイラ一式など）は nix/darwin.nix の homebrew / packages.txt に残す。
  # perl（cpanm）と ruby（gem）は残す。Nix の store は読み取り専用で、cpanm や gem install が
  # 自分の prefix に書き込めないため（npm -g は .zshenv の NPM_CONFIG_PREFIX で ~ に向けている）。
  # markdown-reader は私用フォークが private リポジトリにあり、switch（Mac では root で動く）
  # から取得できないので、make markdown-reader（etc/markdown-reader.sh）で ~/.local/bin に入れる。
  home.packages =
    with pkgs;
    [
      bat
      cmake
      eza
      fzf
      gh
      hackgen-nf-font
      jq
      (callPackage ./pkgs/mosh.nix { })
      neovim
      nkf
      pipx
      ripgrep
      sheldon
      silver-searcher-ng # ag。silver-searcher は nixpkgs から削除済み
      (if isLinux then callPackage ./pkgs/tmux.nix { } else tmux)
      tree-sitter
      unzip
      uv
      vim
    ]
    ++ lib.optionals isDarwin [
      # gdate / gtimeout（Claude の hook が使う）。接頭辞なしの coreutils は ls や cp を
      # GNU 版で上書きしてしまう。
      coreutils-prefixed
    ]
    # 言語の実行環境。rustup はツールチェーン（stable / nightly、musl などの target）を
    # ~/.rustup に入れる今の使い方のまま、rustup 本体だけを Nix で入れる。ツールチェーン
    # ごと Nix にする rust-overlay / fenix は、プロジェクトごとの切り替えに合わない。
    ++ [
      bun
      codex
      nodejs_22
      pnpm
      rustup
    ]
    ++ lib.optionals isLinux [
      xclip # X11 のクリップボード（nvim の "+ レジスタなど）
    ]
    # Neovim の LSP サーバーとフォーマッタ。.config/nvim/lua/plugins/lsp/config.lua の
    # vim.lsp.enable と plugins/conform.lua の formatters_by_ft に対応させる。
    ++ [
      bash-language-server
      black
      clang-tools # clang-format
      isort
      lua-language-server
      prettier
      stylua
      typescript-language-server # TypeScript を同梱している
    ];

  # Linux で ~/.local/share/fonts の HackGen を fontconfig に見せる。macOS は home-manager が
  # ~/Library/Fonts/HomeManager にコピーする。
  fonts.fontconfig.enable = true;

  programs.git = {
    enable = true;
    settings = {
      user = {
        name = "nitomoki";
        email = "nitomoki.2@gmail.com";
      };
      # `gh auth setup-git` と同じ設定。gh 自身が書くと gh の絶対パスが焼き込まれ、gh の
      # 入れ方が変わると壊れる（brew 版を消したときに実際に壊れた）。空の値は、OS の
      # git が既定で持つ osxkeychain などを外すため。
      credential = lib.genAttrs [ "https://github.com" "https://gist.github.com" ] (_: {
        helper = [
          ""
          "!${lib.getExe pkgs.gh} auth git-credential"
        ];
      });
    };
  };

  home.file =
    lib.genAttrs homeDotfiles (f: {
      source = link f;
    })
    // lib.mergeAttrsList (
      map (
        d:
        linkChildren {
          rel = ".config/${d}";
          exclude = lib.optionals (d == "wezterm") weztermEnvFiles;
        }
      ) configDirs
    )
    // lib.optionalAttrs (builtins.pathExists (src + "/.config/wezterm/wezterm_${machine}.lua")) {
      ".config/wezterm/wezterm_env.lua".source = link ".config/wezterm/wezterm_${machine}.lua";
    }
    # obsidian.service は Ubuntu でだけ配る。NixOS には Obsidian を入れていない。
    # submoduleSupport.enable は home-manager が NixOS（や nix-darwin）のモジュールとして
    # 動くときに立つ。
    // lib.optionalAttrs (isLinux && !config.submoduleSupport.enable) (
      lib.genAttrs systemdUserFiles (f: {
        source = link f;
      })
    )
    # markdown-reader は設定の場所を Rust の dirs::config_dir() で決めるため、macOS では
    # ~/Library/Application Support を読む。
    // lib.optionalAttrs isDarwin {
      "Library/Application Support/markdown-reader/config.toml".source =
        link ".config/markdown-reader/config.toml";
    }
    # .claude のディレクトリは丸ごとリンクせず中身を 1 つずつリンクする。~/.claude/commands
    # などは Claude Code 自身も実ディレクトリとして作るため。
    // lib.genAttrs (map (f: ".claude/${f}") claudeFiles) (f: {
      source = link f;
    })
    // lib.mergeAttrsList (map (d: linkChildren { rel = ".claude/${d}"; }) claudeDirs)
    // lib.optionalAttrs hasMachineSkills (linkChildren {
      rel = machineSkills;
      to = ".claude/skills";
    });

  # GNOME のデスクトップがあるのは Nucbox だけ。WSL2 には GNOME も dconf も無い。
  dconf.settings = lib.mkIf (machine == "nucbox") {
    "org/gnome/shell/extensions/dash-to-dock" = {
      autohide = false;
      dock-fixed = false;
      intellihide = false;
    };
    "org/gnome/libgnomekbd/keyboard".options = [ "ctrl\tctrl:nocaps" ]; # Caps Lock を Ctrl に
    "org/gnome/desktop/interface".gtk-key-theme = "Emacs";
  };

  # ホームのフォルダ名は日本語にせず英語にする（ja_JP のままだと xdg-user-dirs が
  # 「デスクトップ」などを作る）。音楽・画像などは専用のフォルダを作らずホームを指す。
  xdg.userDirs = lib.mkIf (machine == "nucbox") {
    enable = true;
    package = null; # OS の xdg-user-dirs を使う（Ubuntu も NixOS の GNOME も入れている）
    setSessionVariables = false;
    desktop = "${config.home.homeDirectory}/Desktop";
    download = "${config.home.homeDirectory}/Downloads";
    documents = "${config.home.homeDirectory}/Documents";
    templates = config.home.homeDirectory;
    publicShare = config.home.homeDirectory;
    music = config.home.homeDirectory;
    pictures = config.home.homeDirectory;
    videos = config.home.homeDirectory;
    projects = null;
  };

  # obsidian.service は GUI セッションで起動させるもの。home-manager にユニットの
  # 起動・再起動を任せると、ssh から switch しただけで Obsidian が立ち上がる。
  systemd.user.startServices = lib.mkIf isLinux false;

  home.activation = {
    # 他マシン専用に移したスキルなど、配布元が消えた古いリンクを掃除する。
    # home-manager が張ったリンクは自分で外すが、以前 ln -s で張ったリンクは残るため。
    claudeSkillsCleanup = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      for l in "$HOME/.claude/skills/"* "$HOME/.claude/skills/".[!.]*; do
        if [ -L "$l" ] && [ ! -e "$l" ]; then
          verboseEcho "unlink $l (リンク切れ)"
          run rm -f "$l"
        fi
      done
    '';

    # ~/.claude/settings.json は symlink にせず、共有設定をローカルの実ファイルへ
    # マージする。/model などの書き込み先がこのファイルなので、symlink にすると
    # dotfiles が汚れる。claudeLocalKeys はローカル側の値を残す。
    # claude/ に置くのは、.claude/ 直下だと dotfiles で作業したときにプロジェクト設定
    # として二重に読まれ、hook が 2 回動くため。
    #
    # moshi の hook は、共有設定では「moshi-hook があれば exec する」guarded 形式で持ち、
    # moshi-hook が入っているマシンでだけ `'<HOME>/.local/bin/moshi-hook' claude-hook` に
    # 書き換える。moshi-hook doctor は install が書く絶対パス形式と完全一致で照合し、
    # guarded 形式だと hook が最新でも「hooks out of date」と判定するため。絶対パスを
    # 共有設定に直書きしないのは、ホームの場所がマシンで違い（Mac は /Users）、
    # moshi の無いマシンでは hook が毎回 exit 127 になるため。
    # CLAUDE_CODE_PLUGIN_DIRS も doctor が見ている。指す先の ~/.claude/moshi-plugin は
    # moshi-hook install（doctor --yes）が作るもので dotfiles には持たないので、
    # そのディレクトリがあるときだけ足す。
    claudeSettings = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      settings="$HOME/.claude/settings.json"
      shared="${dotfilesDir}/claude/settings.dotfiles.json"
      run mkdir -p "$HOME/.claude"
      if [ -L "$settings" ]; then run rm -f "$settings"; fi
      if [ ! -f "$settings" ]; then run cp "$shared" "$settings"; fi
      if [ -z "''${DRY_RUN:-}" ]; then
        moshiCmd=""
        if [ -x "$HOME/.local/bin/moshi-hook" ]; then
          moshiCmd="'$HOME/.local/bin/moshi-hook' claude-hook"
        fi
        moshiPlugin=""
        if [ -d "$HOME/.claude/moshi-plugin" ]; then moshiPlugin="$HOME/.claude/moshi-plugin"; fi
        ${lib.getExe pkgs.jq} -s --arg moshiCmd "$moshiCmd" --arg moshiPlugin "$moshiPlugin" '
          .[1] + (.[0] | {${claudeLocalKeys}} | with_entries(select(.value != null)))
          | if $moshiCmd == "" then . else
              (.hooks[][].hooks[]
               | select(.command | contains("moshi-hook") and startswith("if ["))
               | .command) |= $moshiCmd
            end
          | if $moshiPlugin == "" then . else .env.CLAUDE_CODE_PLUGIN_DIRS = $moshiPlugin end
        ' "$settings" "$shared" > "$settings.tmp" \
          && mv "$settings.tmp" "$settings"
      fi
    '';

    # sheldon の lock には zsh/*.zsh を展開したファイル一覧が焼き込まれ、lock は
    # plugins.toml が変わったときしか作り直されない。zsh/ にファイルを足しても
    # 読まれないままになる（zsh/tmux.zsh で実際に起きた）ので、毎回作り直す。
    # 既存プラグインまで更新したくないので --update は付けない。
    sheldonLock = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      if ! out=$(run ${lib.getExe pkgs.sheldon} lock 2>&1); then
        warnEcho "sheldon lock に失敗（既存の lock を保持）: $out"
      fi
    '';
  }
  // lib.optionalAttrs isDarwin {
    # wezterm.lua は term = "wezterm" だが、macOS 版 WezTerm.app は terminfo を同梱せず
    # OS にも無い。未登録だと zsh の行編集（BS・カーソル移動）が壊れる。
    # etc/terminfo/wezterm.terminfo は公式リポジトリの termwiz/data/ から取得したもの。
    weztermTerminfo = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      run /usr/bin/tic -x -o "$HOME/.terminfo" "${dotfilesDir}/etc/terminfo/wezterm.terminfo"
    '';
  };
}
