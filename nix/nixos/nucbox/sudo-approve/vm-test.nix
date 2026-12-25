# 実機の sudo を触らずに PAM への組み込みを確かめる。NucBox で
# `nix build .#checks.x86_64-linux.sudo-approve` を実行する（KVM が要る）。
{ pkgs }:
let
  py = pkgs.python3.withPackages (p: [ p.cryptography ]);

  # テスト専用の鍵。
  keys = pkgs.runCommand "sudo-approve-test-keys" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    for k in good bad; do
      openssl ecparam -name prime256v1 -genkey -noout -out $out/$k.pem
    done
    openssl ec -in $out/good.pem -pubout -outform DER | tail -c 65 | base64 -w0 > $out/good.pub
  '';

  tailscaled = pkgs.writers.writePython3 "fake-tailscaled" { flakeIgnore = [ "E501" ]; } ''
    import http.server
    import json
    import os
    import socketserver

    PATH = "/run/tailscale/tailscaled.sock"


    class H(http.server.BaseHTTPRequestHandler):
        def address_string(self):
            return "unix"

        def do_GET(self):
            b = json.dumps({"Peer": {
                "a": {"DNSName": "test-mac.example.ts.net.", "TailscaleIPs": ["127.0.0.1"]},
                "b": {"DNSName": "stranger.example.ts.net.", "TailscaleIPs": ["127.0.0.9"]},
            }}).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)


    os.makedirs(os.path.dirname(PATH), exist_ok=True)
    s = socketserver.ThreadingUnixStreamServer(PATH, H)
    os.chmod(PATH, 0o666)
    s.serve_forever()
  '';

  # 使い方: approver good|bad|deny|ignore
  approver = pkgs.writeScriptBin "approver" ''
    #!${py}/bin/python3
    import base64
    import json
    import sys
    import urllib.request
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec

    URL = "http://127.0.0.1:7373/v1/"
    mode = sys.argv[1]
    while True:
        items = json.load(urllib.request.urlopen(URL + "pending"))
        if not items:
            continue
        it = items[0]
        raw = base64.b64decode(it["payload"])
        with open("/tmp/seen", "a") as f:
            f.write(raw.decode() + "\n")
        if mode == "ignore":
            urllib.request.urlopen(URL + "pending?known=" + it["id"]).read()
            continue
        body = {"id": it["id"], "approve": mode != "deny"}
        if mode != "deny":
            with open("${keys}/" + mode + ".pem", "rb") as f:
                k = serialization.load_pem_private_key(f.read(), None)
            sig = k.sign(b"nucbox-sudo-approve-v1\0" + raw, ec.ECDSA(hashes.SHA256()))
            body["signature"] = base64.b64encode(sig).decode()
        urllib.request.urlopen(urllib.request.Request(URL + "respond", json.dumps(body).encode(), method="POST"))
  '';

  # 端末から sudo を打つ人の代わり。使い方: typist -|enter|ctrl-c PASSWORDS COMMAND...
  # 承認待ちの表示が出たら 1 つ目の引数のキーを、パスワードを聞かれたら PASSWORDS をカンマ区切りの順に打つ。
  typist = pkgs.writeScriptBin "typist" ''
    #!${py}/bin/python3
    import os
    import pty
    import sys

    keys = {"-": "", "enter": "\r", "ctrl-c": "\x03"}[sys.argv[1]]
    passwords, cmd = sys.argv[2].split(","), sys.argv[3:]
    pid, fd = pty.fork()
    if pid == 0:
        os.execvp(cmd[0], cmd)
    out, mark = b"", 0
    while True:
        try:
            b = os.read(fd, 4096)
        except OSError:
            break
        if not b:
            break
        out += b
        new = out[mark:]
        if "切り替え".encode() in new:
            mark = len(out)
            if keys:
                os.write(fd, keys.encode())
        elif b"assword" in new and new.rstrip().endswith(b":"):
            mark = len(out)
            os.write(fd, passwords.pop(0).encode() + b"\n")
    sys.stdout.write(out.decode(errors="replace"))
    sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
  '';
in
pkgs.testers.runNixOSTest {
  name = "sudo-approve";
  nodes.machine =
    { ... }:
    {
      imports = [ ./. ];
      networking.hostName = "machine";
      users.users.tomoki = {
        isNormalUser = true;
        password = "pw";
        extraGroups = [ "wheel" ];
      };
      environment.systemPackages = [
        approver
        typist
        pkgs.tmux
      ];
      systemd.services.fake-tailscaled = {
        wantedBy = [ "multi-user.target" ];
        before = [ "sudo-approve.service" ];
        serviceConfig.ExecStart = tailscaled;
      };
      services.sudo-approve = {
        enable = true;
        user = "tomoki";
        timeoutSeconds = 8;
        devices = [
          {
            name = "mac";
            tailscale = "test-mac";
            publicKeys = [ (builtins.readFile "${keys}/good.pub") ];
          }
        ];
      };
    };

  testScript = ''
    import time

    # setsid で切り離さないと、テストドライバが通信に使っている端末にヘルパーが案内を書いてしまう。
    def user(cmd, ip="127.0.0.1"):
        return f"setsid -w runuser -u tomoki -- env SSH_CONNECTION='{ip} 1 127.0.0.1 22' {cmd}"

    def approver(mode):
        machine.succeed("systemctl stop approver || true; systemctl reset-failed approver || true; rm -f /tmp/seen; touch /tmp/seen")
        if mode:
            machine.succeed(f"systemd-run --unit=approver /run/current-system/sw/bin/approver {mode}")
            time.sleep(1)

    def seen():
        return int(machine.succeed("wc -l < /tmp/seen"))

    machine.wait_for_unit("sudo-approve.service")
    machine.wait_for_open_port(7373)
    print(machine.succeed("cat /etc/pam.d/sudo"))

    with subtest("正しい署名なら、端末が無くてもパスワードなしで通る"):
        approver("good")
        assert machine.succeed(user("sudo -k id -u")).strip() == "0"
        assert "sudo -k id -u" in machine.succeed("cat /tmp/seen")

    with subtest("端末からも承認だけで通る"):
        out = machine.succeed(user("typist - - sudo -k id -u"))
        assert "assword" not in out, out

    with subtest("sudo -n は承認を求めずに失敗する"):
        approver("good")
        machine.fail(user("sudo -k -n true"))
        assert seen() == 0

    with subtest("登録されていないデバイスからは承認を求めない"):
        machine.fail(user("sudo -k true", ip="127.0.0.9"))
        assert seen() == 0

    with subtest("未登録の鍵の署名では通らず、パスワードなら通る"):
        approver("bad")
        machine.fail(user("sudo -k true"))
        out = machine.succeed(user("typist - pw sudo -k id -u"))
        assert "署名を確認できません" in out, out

    with subtest("拒否するとパスワードになり、打ち間違えても再び承認を求めない"):
        approver("deny")
        out = machine.succeed(user("typist - wrong,pw sudo -k id -u"))
        assert "拒否されました" in out, out
        assert seen() == 1

    with subtest("時間切れでパスワードになる"):
        approver("ignore")
        out = machine.succeed(user("typist - pw sudo -k id -u"))
        assert "時間切れ" in out, out

    with subtest("Enter と Ctrl-C ですぐにパスワードへ切り替わる"):
        for key in ["enter", "ctrl-c"]:
            approver("ignore")
            start = time.time()
            machine.succeed(user(f"typist {key} pw sudo -k id -u"))
            assert time.time() - start < 6

    with subtest("デバイスにつながらなければ待たずにパスワードになる"):
        approver(None)
        time.sleep(1)
        start = time.time()
        out = machine.succeed(user("typist - pw sudo -k id -u"))
        assert "届きません" in out, out
        assert time.time() - start < 6

    with subtest("中継サービスが止まっていてもパスワードで通る"):
        machine.succeed("systemctl stop sudo-approve")
        machine.succeed(user("typist - pw sudo -k id -u"))
        machine.succeed("systemctl start sudo-approve")
        machine.wait_for_open_port(7373)

    with subtest("tmux では、ペインを作った端末ではなくつないでいる端末に承認を求める"):
        approver("good")
        machine.succeed(user("tmux new-session -d -s t", ip="127.0.0.9"))
        machine.succeed(
            "systemd-run --unit=client --uid=tomoki -E TERM=xterm -E 'SSH_CONNECTION=127.0.0.1 1 127.0.0.1 22'"
            " /run/current-system/sw/bin/typist - - /run/current-system/sw/bin/tmux attach -t t"
        )
        machine.wait_until_succeeds("runuser -u tomoki -- tmux list-clients | wc -l | awk '$1==1{f=1} END{exit !f}'")
        machine.succeed("runuser -u tomoki -- tmux send-keys -t t 'sudo -k id -u > /tmp/tmux-out' Enter")
        machine.wait_until_succeeds("test \"$(cat /tmp/tmux-out)\" = 0", timeout=15)

    with subtest("一般ユーザーは中継のソケットに触れない"):
        machine.fail("runuser -u tomoki -- ls /run/sudo-approve/")
  '';
}
