# NucBox G10（Ryzen 5 3500U、Radeon Vega の iGPU、NVMe 1 本）。
# nixos-generate-config の出力ではなく、Ubuntu で調べた値から書いたもの。入れるときに
# 生成される hardware-configuration.nix と見比べ、足りないモジュールがあれば足す。
{ modulesPath, ... }:
{
  imports = [ (modulesPath + "/installer/scan/not-detected.nix") ];

  nixpkgs.hostPlatform = "x86_64-linux";

  boot.initrd.availableKernelModules = [
    "nvme"
    "xhci_pci"
    "usb_storage"
    "sd_mod"
    "usbhid"
  ];
  boot.kernelModules = [ "kvm-amd" ];

  # root は Ubuntu の ext4 を縮めて空けた場所に、ラベル nixos で作る（doc/nixos-nucbox.md）。
  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
  };
  # ESP（1GiB）は Ubuntu と共用する。Ubuntu の GRUB と shim も同じ場所にある。
  fileSystems."/boot" = {
    device = "/dev/disk/by-uuid/7E4D-1222";
    fsType = "vfat";
    options = [
      "fmask=0077"
      "dmask=0077"
    ];
  };

  # user-1000.slice の MemorySwapMax=4G は swap があって初めて意味を持つ。
  swapDevices = [
    {
      device = "/var/lib/swapfile";
      size = 4096;
    }
  ];

  hardware.cpu.amd.updateMicrocode = true;
  # RTL8822CE の Wi-Fi（rtw88）と、内蔵と USB ドングル（TP-Link UB500）の Bluetooth（rtl_bt）
  hardware.enableRedistributableFirmware = true;
  hardware.bluetooth.enable = true;
}
