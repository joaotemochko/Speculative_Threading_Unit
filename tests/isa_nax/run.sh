#!/bin/bash
# Suíte ISA oficial (rv64 ui um ua uc uf ud) no NaxRiscv, com e sem os ganchos da STU.
cd "$(dirname "$0")/../.."; RVT=${RVTESTS:-$HOME/Nebula_Core/build/riscv-tests}; CC=${RISCV:-$HOME/eda/riscv}/bin/riscv64-unknown-elf-gcc; O=build/nax/isa; mkdir -p $O; export RVT CC O
ls $RVT/isa/rv64{ui,um,ua,uc,uf,ud}/*.S | xargs -P 14 -I{} sh -c 'f={}; n=$(basename $(dirname $f))-$(basename $f .S); $CC -march=rv64gc -mabi=lp64 -static -mcmodel=medany -nostdlib -nostartfiles -Wl,--no-warn-rwx-segments -Itests/isa_nax -I$RVT/env -I$RVT/isa/macros/scalar -T$RVT/env/p/link.ld $f -o $O/$n || echo "NÃO COMPILA $n"'
for s in base/VSocBase stu/VSocStu; do echo "== $s"; ls $O/* | xargs -P 10 -I{} sh -c 'build/nax/'$s' --max-cycles=300000 {} 2>&1 | grep -q "ret=0 " && echo PASS || echo FALHA $(basename {})' | sort | uniq -c; done
