#!/bin/bash
# Gera e compila o NaxRiscv de 2 harts com e sem a STU.
#   build.sh fetch            clona o NaxRiscv no commit testado e aplica os ganchos
#   build.sh gen  base|stu    Verilog a partir do SpinalHDL (precisa de JDK 17 e sbt no PATH)
#   build.sh sim  base|stu [sufixo]     simulador em build/nax/<base|stu><sufixo>
# THREADS=4 build.sh sim ...: simulador com 4 threads (Linux)
# Variantes da STU: P="GRAN=1 TRIP=1'b0 PRE=1'b0 READ_DEPTH=32" build.sh sim stu _x
set -e
R=$(cd "$(dirname "$0")/../.." && pwd); cd "$R"; N=build/tp/nax; I=integration/naxriscv
[ -f build/tp/env.sh ] && . build/tp/env.sh
case $1 in
fetch)
  git clone https://github.com/SpinalHDL/NaxRiscv $N; cd $N; git checkout -q 9f452d5
  git submodule update --init ext/SpinalHDL ext/rvls; git apply ../../../$I/naxriscv_stu_hooks.patch;;
gen)
  mkdir -p build/tp/gen/$2; rm -f build/tp/gen/$2/*; cd $N
  sbt "runMain naxriscv.stu.Gen $2 $PWD/../gen/$2" > ../gen/$2.log 2>&1 || { grep -E "\[error\]|Exception" ../gen/$2.log | head -40; exit 1; };;
sim)
  k=$2; TOP=Soc${k^}; D=build/nax/$k$3; G=build/tp/gen/$k; W=$I/stu_nax.sv
  rm -rf $D; mkdir -p $D; sed -i "s#readmemb(\"Soc#readmemb(\"$R/$G/Soc#" $G/$TOP.v
  if [ -n "$P" ]; then
    V=$D.sv; cp $W $V
    for x in $P; do sed -i -E "s/^(  parameter (int|bit) ${x%%=*} *= )[^,\/ ]+/\1${x#*=}/" $V; done; W=$V
  fi
  if [ $k = base ]; then X="-CFLAGS -DBASELINE"
  else X="src/stu_pkg.sv $I/sv.vlt $(ls src/*.sv | grep -v 'pkg\|stu_top\|stu_store_b') $W"; fi
  export CXX=g++
  ${VERILATOR:-$HOME/eda/riscv/bin/verilator} --output-split 8000 --cc --exe --build -j 14 ${THREADS:+--threads $THREADS} -O3 --assert --x-assign fast --x-initial fast \
    -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN -Wno-UNOPTFLAT -Wno-TIMESCALEMOD -DSTU_TAPS=2 -DSTU_PA=32 \
    --prefix V$TOP --top-module $TOP -CFLAGS "-O2 -std=c++17 -DTOP=V$TOP" $X --Mdir $D $G/$TOP.v $R/sim/stu_sim_nax.cpp > $D.log 2>&1 \
    || { grep -A6 -m5 "%Error\|error:" $D.log; exit 1; };;
*) sed -n 2,7p "$0";;
esac
