#!/bin/bash
# lacos.sh prog.elf: laços onde o modelo vê ganho, e em que função cada um está
R=$(cd "$(dirname "$0")/../.." && pwd); K=$R/build/spike; P=~/eda/riscv/bin/riscv64-unknown-elf-; e=$1; export PATH=$K/bin:$PATH
b=$(${P}nm $e | awk '$3=="roi_begin"{print $1}'); f=$(${P}nm $e | awk '$3=="roi_end"{print $1}')
echo "== $(basename $e .elf)"
timeout 100 $K/o/spike --isa=rv64gc -m0x80000000:0x4000000,0x10000000:0x1000 --disable-dtb --log-commits --log=/dev/stdout $e 2>/dev/null </dev/null | LACOS=1 $K/limite $b $f ${CAP:-400000} l | grep -v "^n=" | while read -r l; do
  a=${l%% *}; case $a in 8*) echo "$l";; *) echo "$l";; esac; done | grep -v "atual="
