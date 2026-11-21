# run_sweep.tcl: run tb_fp8_div_sweep for all four EARLY_EXIT / CORRECTION combinations
# and collect the CSVs and simulation logs in ./sweep_results.
#
# Usage (Vivado Tcl console, project already open, all design .v files added as Design
# Sources and tb_fp8_div_sweep.v added as a Simulation Source):
#     cd <folder that contains this script>
#     source run_sweep.tcl
#
# MODE 0 = all 65,536 pairs, 1 = directed list in the testbench, 2 = vectors.mem
set mode  0
set vec_n 0          ;# MODE 2 only: number of lines in vectors.mem

set outdir [file normalize ./sweep_results]
file mkdir $outdir

set_property top tb_fp8_div_sweep [get_filesets sim_1]
update_compile_order -fileset sim_1

if {$mode == 2} {
    # a .mem file in the simulation fileset is copied to the xsim run directory
    add_files -fileset sim_1 [file normalize ./vectors.mem]
}

foreach cfg {{0 0} {0 1} {1 0} {1 1}} {
    lassign $cfg e c
    set_property generic "EARLY_EXIT=$e CORRECTION=$c MODE=$mode VEC_N=$vec_n" [get_filesets sim_1]
    launch_simulation
    run all
    set simdir [file join [get_property DIRECTORY [current_project]] [current_project].sim sim_1 behav xsim]
    file copy -force [file join $simdir sweep_E${e}_C${c}.csv] $outdir
    file copy -force [file join $simdir simulate.log] [file join $outdir sim_E${e}_C${c}.log]
    close_sim
}
puts "Done. Results in $outdir"
