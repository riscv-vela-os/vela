echo "xv6-zig: booting Milk-V Duo 256M (kernel Image at 0x80200000)"
mmc dev 0
load mmc 0:1 0x80200000 Image
booti 0x80200000 ${fdtcontroladdr}
