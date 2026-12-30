# =============================================================================
# STU — build e testes sobre o Supernova (OoO, commit de 4) ou o Nebula (em ordem, 2).
# Os repositórios dos núcleos não são alterados: o RTL é copiado para build/ e recebe
# integration/<núcleo>/<núcleo>_stu_hooks.patch.
#   make sims  [CORE=supernova|nebula] [N=2|4|8]   simuladores com e sem STU
#   make test  [CORE=...]    correção: PCs e RAM iguais aos do núcleo original
#   make bench [CORE=...]    desempenho com e sem STU
# =============================================================================
CORE      ?= supernova
N         ?= 2
NEBULA    ?= $(HOME)/Nebula_Core
SUPERNOVA ?= $(HOME)/Supernova_Core
RISCV     ?= $(HOME)/eda/riscv
VERILATOR ?= $(RISCV)/bin/verilator
CC_RV     := $(RISCV)/bin/riscv64-unknown-elf-gcc
export CXX := g++
B         := $(abspath build)
TARGET_LEN ?= 1024
MIN_LEN    ?= 128
SFX       ?=
J         ?= 16

COMMON := common/%_pkg common/%_csr frontend/%_rvc_expander frontend/%_decoder frontend/%_fetch cache/%_icache \
          memory/%_tlb memory/%_pma memory/%_pmp memory/%_ptw backend/%_lsu backend/%_div fpu/%_fpu
ifeq ($(CORE),nebula)
 SRC  := $(NEBULA)
 TW   := 2
 DEF  := -DSTU_NEBULA -DSTU_TAPS=2
 MODS := $(COMMON) core/%_core_full
else
 SRC  := $(SUPERNOVA)
 TW   := 4
 DEF  := -DSTU_TAPS=4
 MODS := $(COMMON) backend/%_iq backend/%_rename core/%_core
endif
C    := $(B)/$(CORE)
RTL  := $(subst %,$(CORE),$(MODS) cluster/%_interconnect)
STU  := $(addprefix src/,stu_pkg.sv stu_safety_filter.sv stu_loop_detector.sv \
        stu_profit_predictor.sv stu_live_in_table.sv stu_context_manager.sv stu_store_buffer.sv \
        stu_memory_tracker.sv stu_read_set.sv stu_validator.sv stu_perf_counters.sv stu_fork_controller.sv stu_engine.sv stu_top.sv)
VF   := --output-split 8000 --cc --exe --build -j $(J) -O3 --assert --x-assign fast --x-initial fast -Wno-fatal -Wno-WIDTH -Wno-UNUSED \
        -Wno-UNOPTFLAT -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY -Wno-CASEINCOMPLETE -Wno-USEBEFOREDECL
CXXF := -O2 -std=c++17 -I$(SRC)/tb/sim -DTW=$(TW)

KERNELS := vecmap dot reduce hash matmul daxpy collatz stencil histogram prefix list atomic fpsum
RVB     := median qsort rsort towers vvadd multiply mm dhrystone spmv memcpy
CF      := -march=rv64gc -mabi=lp64d -mcmodel=medany -O2 -fno-tree-loop-distribute-patterns -Wl,--no-warn-rwx-segments

# simuladores: base<n> = cluster original com n núcleos; stu<n> = n núcleos com n/2 STUs
sims: $(C)/base1/Vbase $(C)/stu$(N)$(SFX)/Vstu_cluster
base: $(C)/base$(N)/Vbase

$(C)/base%/Vbase: sim/stu_sim.cpp
	@mkdir -p $(C)
	@rm -rf $(@D); mkdir -p $(@D); echo "  VERILATE $(@D)"; $(VERILATOR) $(VF) --prefix Vbase --top-module $(CORE)_cluster -GNUM_CORES=$* -CFLAGS "$(CXXF) -DBASELINE -DTOP=Vbase -DNCORES=$*" \
	  --Mdir $(@D) $(RTL:%=$(SRC)/rtl/%.sv) $(SRC)/rtl/cluster/$(CORE)_cluster.sv $(abspath $<) > $(@D).log 2>&1 || (grep -A5 %Error $(@D).log; false)

$(C)/.ok: integration/$(CORE)/$(CORE)_stu_hooks.patch
	@rm -rf $(C)/rtl && mkdir -p $(C) && cp -r $(SRC)/rtl $(C)/
	patch -s -d $(C) -p1 < $<
	@rm -rf $(C)/simrtl && cp -r $(C)/rtl $(C)/simrtl
	@# só na cópia de simulação: hart id como porta, para o Verilator gerar o núcleo uma vez
	@sed -i "s/^\( *\)input  wire *clk,/\1input  wire [63:0] hart_id,\n&/; s/#(.HART_ID(HART_ID)) u_csr (/u_csr (.hart_id,/; s/64'(HART_ID)/hart_id/" \
	  $(C)/simrtl/common/$(CORE)_csr.sv $(C)/simrtl/core/$(CORE)_core$(if $(filter nebula,$(CORE)),_full).sv
	@printf '`verilator_config\nno_inline -module "$(CORE)_core$(if $(filter nebula,$(CORE)),_full)"\nno_inline -module "stu_top"\n' > $(C)/sim.vlt
	@printf '`verilator_config\nhier_block -module "$(CORE)_core$(if $(filter nebula,$(CORE)),_full)"\nhier_block -module "stu_top"\n' > $(C)/simh.vlt
	@touch $@

# acima de 2 núcleos: modelo hierárquico (núcleo e STU compilados uma vez), senão não cabe na memória
HIER := $(filter-out 2,$(N))
$(C)/stu$(N)$(SFX)/Vstu_cluster: sim/stu_sim.cpp $(STU) integration/stu_cluster.sv $(C)/.ok
	@rm -rf $(@D); mkdir -p $(@D); echo "  VERILATE $(@D)"
	@($(VERILATOR) $(if $(HIER),$(filter-out --build,$(VF)) --hierarchical,$(VF)) $(DEF) -DSTU_HARTID_PORT --top-module stu_cluster \
	  -GNUM_CORES=$(N) -GTARGET_LEN=$(TARGET_LEN) -GMIN_LEN=$(MIN_LEN) \
	  -CFLAGS "$(CXXF) -DTOP=Vstu_cluster -DNCORES=$(N)" --Mdir $(@D) \
	  $(C)/sim$(if $(HIER),h).vlt $(STU) $(RTL:%=$(C)/simrtl/%.sv) integration/stu_cluster.sv $(abspath $<) \
	  $(if $(HIER),; $(MAKE) -C $(@D) -f Vstu_cluster_hier.mk -j $(J) VM_HIER_VERILATOR=$(VERILATOR) hier_build)) \
	  > $(@D).log 2>&1 || (grep -A5 -m3 Error $(@D).log; false)

elfs: $(KERNELS:%=$(B)/elf/%.elf) $(RVB:%=$(B)/elf/rv_%.elf)
$(B)/elf/%.elf: tests/kernels.c tests/crt.S tests/link.ld
	@mkdir -p $(B)/elf
	$(CC_RV) $(CF) -DK_$* -nostartfiles -T tests/link.ld tests/crt.S $< -lgcc -o $@

.PHONY: sims base elfs

# benchmarks do riscv-tests, com o crt deste repositório e a mesma região medida (main)
RVT := $(NEBULA)/build/riscv-tests
$(B)/elf/rv_%.elf: tests/rv_wrap.c tests/rv_pre.h tests/crt.S tests/link.ld
	@mkdir -p $(B)/elf
	$(CC_RV) $(CF) -std=gnu99 -fpermissive -DPREALLOCATE=1 -ffast-math -fno-common -fno-builtin-printf -Dmain=bench_main -include tests/rv_pre.h $(if $(filter mm,$*),-DMM) -I$(RVT)/env -I$(RVT)/benchmarks/common -I$(RVT)/benchmarks/$* \
	  -nostartfiles -T tests/link.ld tests/crt.S $(filter-out %/pmp.c,$(wildcard $(RVT)/benchmarks/$*/*.c)) $< -lm -lc -lgcc -o $@

# testes de cluster: build/elf/mt_<TESTE>_<harts>.elf
mt-elfs: $(foreach n,4 8,$(foreach t,PAR ONE BUSY ORDER RSV,$(B)/elf/mt_$(t)_$(n).elf))
$(B)/elf/mt_%.elf: tests/mt.c tests/mt.S tests/link.ld
	@mkdir -p $(B)/elf
	$(CC_RV) $(CF) -DT_$(firstword $(subst _, ,$*)) -DNH=$(lastword $(subst _, ,$*)) -nostartfiles -T tests/link.ld tests/mt.S $< -lgcc -o $@

# suíte ISA oficial (ambiente -p) no núcleo com os ganchos da STU
ISA_OUT := $(B)/isa
ISA_SRC := $(foreach s,ui um ua uc uf ud,$(wildcard $(RVT)/isa/rv64$(s)/*.S))
ISA_ELF := $(foreach f,$(ISA_SRC),$(ISA_OUT)/$(notdir $(patsubst %/,%,$(dir $(f))))-$(basename $(notdir $(f))))
isa-elfs: $(ISA_ELF)
$(ISA_OUT)/%:
	@mkdir -p $(ISA_OUT)
	$(CC_RV) -march=rv64gc -mabi=lp64 -static -mcmodel=medany -fvisibility=hidden -nostdlib -nostartfiles -Wl,--no-warn-rwx-segments \
	  -I$(RVT)/env/p -I$(RVT)/isa/macros/scalar -T$(RVT)/env/p/link.ld $(RVT)/isa/$(subst -,/,$(firstword $(subst -, ,$*)))/$(patsubst $(firstword $(subst -, ,$*))-%,%,$*).S -o $@
isa: sims isa-elfs
	@ls $(ISA_OUT)/* | xargs -P 12 -I{} sh -c '$(C)/stu2/Vstu_cluster --max-cycles=300000 {} >/dev/null 2>&1 && echo PASS || echo FALHA {}' | sort | uniq -c

test: sims elfs isa
	python3 tests/run.py --core $(CORE) --set all
	python3 tests/fuzz.py --core $(CORE) -n 100
bench: sims elfs
	python3 tests/run.py --core $(CORE) --set all --lat 10,40 --json $(C)/bench.json
.PHONY: isa isa-elfs test bench

# --- NaxRiscv (núcleo OoO de terceiros, capaz de rodar Linux) ---
# Uma vez: integration/naxriscv/build.sh fetch; depois 'gen base' e 'gen stu'.
nax:
	integration/naxriscv/build.sh sim base
	integration/naxriscv/build.sh sim stu
	python3 tests/build_nax.py
nax-test:
	python3 tests/run_nax.py --cfg stu,off,nocomp,irq,hart1,hart1irq
	python3 tests/fuzz.py --core nax -n 80
	python3 tests/fuzz.py --core nax -n 80 --window 0.5
nax-bench:
	python3 tests/run_nax.py --lat 40 -v
nax-area:
	python3 syn/flow_nax.py synth
	python3 syn/flow_nax.py core base
	python3 syn/flow_nax.py core stu
	python3 syn/flow_nax.py area
.PHONY: nax nax-test nax-bench nax-area
