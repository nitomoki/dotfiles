# ログインセッションの中で起動した tmux は、ペインの scope にシステム側の session-N.scope への
# 依存を付ける。ユーザー側の systemd からは存在しないユニットなので、systemd 262 では
# ユニットのディレクトリが更新されたとき（switch など）に無限ループに入り、応答しなくなる。
# https://github.com/systemd/systemd/issues/44200
#
# 上流の修正（tmux の a550207d）は 3.8 とは前後の行が違い、fetchpatch では当たらない。
# 修正を含む版になると --replace-fail でビルドが止まるので、そのときはこのファイルを消す。
{ tmux }:
tmux.overrideAttrs (old: {
  postPatch = (old.postPatch or "") + ''
    substituteInPlace compat/systemd.c \
      --replace-fail 'if (sd_pid_get_user_unit(parent_pid, &unit) == 0 ||
    	    sd_pid_get_unit(parent_pid, &unit) == 0) {' \
        'if (sd_pid_get_user_unit(parent_pid, &unit) == 0) {'
  '';
})
