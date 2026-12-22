# `make nixos-vm` で作る試験用の VM にだけ効く設定（virtualisation.vmVariant から読む）。
# 実機のシステムには入らない。
{ lib, ... }:
{
  virtualisation = {
    memorySize = 6144;
    cores = 4;
    diskSize = 20480;
    # 実機と同じく GPU のある構成にする（GDM は seat0 の DRM デバイスが無いと起動しない）。
    # 窓は出さない。NucBox には ssh / RDP で入っていて、QEMU の窓を出す先が無いため。
    qemu.options = [
      "-vga virtio"
      "-display none"
    ];
    # 実機の 3389 / 22 とぶつからない番号にし、外から届かないよう 127.0.0.1 にだけ開く。
    forwardPorts = [
      {
        from = "host";
        host.address = "127.0.0.1";
        host.port = 13389;
        guest.port = 3389;
      }
      {
        from = "host";
        host.address = "127.0.0.1";
        host.port = 10022;
        guest.port = 22;
      }
    ];
  };

  # VM の中だけのパスワード。上のとおりポートは 127.0.0.1 にしか開かない。
  users.users.tomoki.initialPassword = "nixos-vm";
  services.openssh.settings.PasswordAuthentication = lib.mkForce true;
}
