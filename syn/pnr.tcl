# Posicionamento, árvore de relógio e roteamento global da STU (stu_top) no OpenROAD.
#   CLK=2.6 UTIL=55 openroad -exit syn/pnr.tcl      (depois de flow.py synth)
# Sem malha de alimentação nem roteamento detalhado: os números são pós-roteamento global.
set root [file dirname [file dirname [file normalize [info script]]]]
set o $root/build/syn
set pdk [expr {[info exists env(NANGATE45)] ? $env(NANGATE45) : "$env(HOME)/eda/pdk/nangate45"}]
set clk [expr {[info exists env(CLK)] ? $env(CLK) : 2.6}]
set util [expr {[info exists env(UTIL)] ? $env(UTIL) : 55}]
set_thread_count [expr {[info exists env(THREADS)] ? $env(THREADS) : 6}]
read_lef $pdk/lef/NangateOpenCellLibrary.tech.lef
read_lef $pdk/lef/NangateOpenCellLibrary.macro.mod.lef
read_liberty $pdk/lib/NangateOpenCellLibrary_typical.lib
foreach m {context_manager fork_controller live_in_table loop_detector memory_tracker perf_counters profit_predictor store_buffer top} { read_verilog $o/stu_$m.net.v }
link_design stu_top
create_clock -name clk -period $clk [get_ports clk]
set_clock_uncertainty 0.05 [get_clocks clk]
set_false_path -from [get_ports rst]
# o núcleo e a interconexão ficam com 40 % do ciclo de cada lado
set ins {}
foreach p [all_inputs] { if {[get_property $p full_name] ni {clk rst}} { lappend ins $p } }
set_input_delay [expr 0.4*$clk] -clock clk $ins
set_output_delay [expr 0.4*$clk] -clock clk [all_outputs]
group_path -name entrada -from $ins
group_path -name saida -to [all_outputs]
source $pdk/setRC.tcl
set_dont_use {TAPCELL_X1 FILLCELL_X1 AOI211_X1 OAI211_X1}
puts "AREA sintese [expr [rsz::design_area]*1e12]"
initialize_floorplan -utilization $util -aspect_ratio 1 -core_space 5 -site FreePDK45_38x28_10R_NP_162NW_34O
make_tracks
place_pins -hor_layers {metal3 metal5} -ver_layers {metal4 metal6}      ;# 8 mil pinos: duas portas de linha inteira de cada lado
global_placement -density 0.68
estimate_parasitics -placement
repair_design
proc grupos {} { foreach g {clk entrada saida} { puts "GRUPO $g"; report_checks -path_delay max -path_group $g -format summary } }
puts "== placed"; grupos; report_checks -path_delay max -path_group clk -fields {net fanout slew cap}
write_db $o/stu_place.odb
repair_clock_inverters
clock_tree_synthesis -buf_list {CLKBUF_X3 CLKBUF_X2} -root_buf CLKBUF_X3 -sink_clustering_enable
set_propagated_clock [all_clocks]
estimate_parasitics -placement
detailed_placement
estimate_parasitics -placement
repair_timing -setup
repair_timing -hold
detailed_placement
check_placement -verbose
set_routing_layers -signal metal2-metal10 -clock metal4-metal10
global_route -allow_congestion -guide_file $o/stu.guide
estimate_parasitics -global_routing
write_db $o/stu_route.odb
puts "== final"
report_design_area
report_worst_slack -max
report_worst_slack -min
report_checks -path_delay max -format full -fields {net fanout}
grupos
report_check_types -max_slew -max_cap -violators
set_power_activity -input -activity 0.1
report_power
write_def $o/stu_top.def
write_db $o/stu_top.odb
