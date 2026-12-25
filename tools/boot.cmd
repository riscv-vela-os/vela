echo "vela: booting Milk-V Duo (kernel Image at 0x80200000)"
mmc dev 0
load mmc 0:1 0x80200000 Image
booti 0x80200000 ${fdtcontroladdr}
