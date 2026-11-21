`timescale 1ns/1ps
// tb_fp8_div_sweep: measures cycles and Goldschmidt iterations per input vector, grouped
// by input tag, for one EARLY_EXIT / CORRECTION setting.
//
// Based on tb_fp8_div_flags (same golden model, same start/valid/ack handshake, same
// result / pass-count / latency checks). What it adds:
//   - every vector gets one TAG (priority order, first match wins):
//         SPECIAL    NaN or zero operand, or divide by zero
//         OVERFLOW   correctly rounded quotient is too large -> NaN (0x7F)
//         UNDERFLOW  correctly rounded quotient is subnormal or flushes to zero
//         POW2_DIV   divisor significand is exactly 1.000 (bypass case)
//         SUBNORMAL  an operand is subnormal (and none of the above)
//         NORMAL     everything else
//   - per-vector measurements:
//         iters  = Goldschmidt passes actually run (counts `step` pulses)
//         cycles = clock cycles from the edge that accepts `start` until `valid` is seen
//                  (states UNPACK .. PACK, or UNPACK + OUTPUT_SPECIAL). The IDLE cycle and
//                  the DONE/valid cycle are not counted. This is the same "latency" the
//                  other testbenches check.
//         corr / denorm = whether the CORRECT / DENORMALIZE state ran (0 or 1)
//   - a per-tag summary table at the end (count, avg/min/max cycles, avg/max iters)
//   - optional CSV, one row per vector: sweep_E<EARLY_EXIT>_C<CORRECTION>.csv
//
// MODE (generic):
//   0 : all 65,536 (a, b) pairs
//   1 : the short directed list written in the "MODE 1" block below (edit it freely)
//   2 : vectors listed in vectors.mem, one 4-hex-digit line per vector = {a, b}
//       (set VEC_N to the number of lines; add vectors.mem as a Simulation Source)
//
// Vivado: add all design .v files as Design Sources, this file as the Simulation Source (top).
//   set_property generic {EARLY_EXIT=1 CORRECTION=1 MODE=0} [get_filesets sim_1]
//   launch_simulation ; run all
// or use run_sweep.tcl to run all four flag combinations in a row.
module tb_fp8_div_sweep;

    parameter EARLY_EXIT = 1;
    parameter CORRECTION = 1;
    parameter MODE       = 0;
    parameter VEC_N      = 0;       // MODE 2: number of vectors in vectors.mem
    parameter LOG_CSV    = 1;       // 1: write one CSV row per vector
    parameter MAX_ULP    = CORRECTION ? 0 : 1;  // allowed result error in steps
    parameter SHOW_FAILS = 20;      // failing vectors to print
    parameter TIMEOUT    = 100;     // cycles to wait for valid

    reg        clk   = 1'b0;
    reg        rst_n = 1'b0;
    reg        start = 1'b0;
    reg        ack   = 1'b0;
    reg  [7:0] a     = 8'd0;
    reg  [7:0] b     = 8'd0;
    wire       valid;
    wire [7:0] result;

    fp8_div #(.EARLY_EXIT(EARLY_EXIT), .CORRECTION(CORRECTION)) dut (
        .clk(clk), .rst_n(rst_n), .start(start), .ack(ack),
        .a(a), .b(b), .valid(valid), .result(result)
    );

    always #5 clk = ~clk;          // 10 ns clock

    // ------------------------------------------------------------------
    // Golden model: correctly rounded quotient (round to nearest even,
    // overflow -> NaN 0x7F, NaN operand or divide by zero -> NaN, zero dividend -> zero)
    // ------------------------------------------------------------------
    function real decode_mag;
        input [6:0] c;
        integer ee;
        real    mm;
        begin
            ee = c[6:3];
            mm = c[2:0];
            if (ee == 0) decode_mag = (mm / 8.0) * $pow(2.0, -6.0);
            else         decode_mag = (1.0 + mm / 8.0) * $pow(2.0, ee - 7);
        end
    endfunction

    function [7:0] golden;
        input [7:0] x;
        input [7:0] y;
        integer i, best_i;
        real    q, v, d, best_d;
        reg     s;
        begin
            s = x[7] ^ y[7];
            if (x[6:0] == 7'h7F || y[6:0] == 7'h7F || y[6:0] == 7'h00)
                golden = 8'h7F;
            else if (x[6:0] == 7'h00)
                golden = {s, 7'h00};
            else begin
                q      = decode_mag(x[6:0]) / decode_mag(y[6:0]);
                best_d = 1.0e30;
                best_i = 0;
                for (i = 0; i <= 127; i = i + 1) begin
                    v = decode_mag(i);
                    d = (v > q) ? (v - q) : (q - v);
                    if (d < best_d || (d == best_d && best_i % 2 == 1 && i % 2 == 0)) begin
                        best_d = d;
                        best_i = i;
                    end
                end
                if (best_i == 127) golden = 8'h7F;   // rounds to 480 -> overflow -> NaN
                else               golden = {s, best_i[6:0]};
            end
        end
    endfunction

    // distance in steps (NaN counts as magnitude 0x7F; sign ignored for NaN and for zeros)
    function integer dist;
        input [7:0] g;
        input [7:0] r;
        integer mg, mr;
        begin
            mg = g[6:0];
            mr = r[6:0];
            if (g[6:0] == 7'h7F || r[6:0] == 7'h7F || (mg == 0 && mr == 0))
                dist = (mg > mr) ? (mg - mr) : (mr - mg);
            else if (g[7] != r[7])
                dist = 1000;
            else
                dist = (mg > mr) ? (mg - mr) : (mr - mg);
        end
    endfunction

    // ------------------------------------------------------------------
    // Expected behaviour of the flags (same rules as tb_fp8_div_flags)
    // ------------------------------------------------------------------
    function is_special;               // NaN or zero operand: skips the divide
        input [7:0] x;
        input [7:0] y;
        begin
            is_special = (x[6:0] == 7'h7F) || (y[6:0] == 7'h7F) ||
                         (y[6:0] == 7'h00) || (x[6:0] == 7'h00);
        end
    endfunction

    function [2:0] div_mant;           // stored mantissa of the normalized divisor significand
        input [7:0] y;
        begin
            if (y[6:3] == 4'd0) begin          // subnormal divisor: normalized by the unpack block
                casez (y[2:0])
                    3'b1??:  div_mant = {y[1:0], 1'b0};
                    3'b01?:  div_mant = {y[0], 2'b00};
                    default: div_mant = 3'b000;
                endcase
            end else
                div_mant = y[2:0];
        end
    endfunction

    function integer exp_passes;       // expected Goldschmidt passes
        input [7:0] x;
        input [7:0] y;
        reg [2:0] m;
        begin
            m = div_mant(y);
            if (is_special(x, y)) exp_passes = 0;
            else if (!EARLY_EXIT) exp_passes = 3;
            else if (m == 3'b000) exp_passes = 0;   // power-of-two divisor: bypass
            else if (m == 3'b111) exp_passes = 1;
            else if (m[2])        exp_passes = 2;
            else                  exp_passes = 3;
        end
    endfunction

    function integer exp_base_lat;     // expected latency before the optional DENORMALIZE cycle
        input [7:0] x;
        input [7:0] y;
        integer p;
        begin
            p = exp_passes(x, y);
            if (is_special(x, y)) exp_base_lat = 2;
            else                  exp_base_lat = p + 4 + ((CORRECTION && p != 0) ? 1 : 0);
        end
    endfunction

    // ------------------------------------------------------------------
    // Tags
    // ------------------------------------------------------------------
    localparam T_NORMAL = 0, T_SUBNORMAL = 1, T_OVERFLOW = 2,
               T_UNDERFLOW = 3, T_POW2 = 4, T_SPECIAL = 5;

    function integer classify;
        input [7:0] x;
        input [7:0] y;
        input [7:0] g;                 // golden result for (x, y)
        reg sub_x, sub_y;
        begin
            sub_x = (x[6:3] == 4'd0) && (x[2:0] != 3'd0);
            sub_y = (y[6:3] == 4'd0) && (y[2:0] != 3'd0);
            if (is_special(x, y))             classify = T_SPECIAL;
            else if (g[6:0] == 7'h7F)         classify = T_OVERFLOW;
            else if (g[6:3] == 4'd0)          classify = T_UNDERFLOW;
            else if (div_mant(y) == 3'b000)   classify = T_POW2;
            else if (sub_x || sub_y)          classify = T_SUBNORMAL;
            else                              classify = T_NORMAL;
        end
    endfunction

    function [8*10-1:0] tag_name;
        input [2:0] t;
        begin
            case (t)
                T_NORMAL:    tag_name = "NORMAL";
                T_SUBNORMAL: tag_name = "SUBNORMAL";
                T_OVERFLOW:  tag_name = "OVERFLOW";
                T_UNDERFLOW: tag_name = "UNDERFLOW";
                T_POW2:      tag_name = "POW2_DIV";
                T_SPECIAL:   tag_name = "SPECIAL";
                default:     tag_name = "?";
            endcase
        end
    endfunction

    // ------------------------------------------------------------------
    // Monitoring: count passes and the CORRECT / DENORMALIZE cycles
    // ------------------------------------------------------------------
    integer steps = 0, dcnt = 0, ccnt = 0;

    always @(posedge clk) begin
        if (dut.step)      steps = steps + 1;      // Goldschmidt passes
        if (dut.denorm_en) dcnt  = dcnt + 1;       // DENORMALIZE cycles
        if (dut.corr_en)   ccnt  = ccnt + 1;       // CORRECT cycles
    end

    // ------------------------------------------------------------------
    // Statistics
    // ------------------------------------------------------------------
    integer vec_idx, n_exact, n_near, n_bad_res, n_bad_pass, n_bad_lat, n_bad_any, n_timeout;
    integer cyc_total;
    integer tag_n    [0:5];
    integer tag_cyc  [0:5];
    integer tag_cmin [0:5];
    integer tag_cmax [0:5];
    integer tag_it   [0:5];
    integer tag_imax [0:5];
    integer tag_bad  [0:5];

    integer fd;
    reg [8*32-1:0] fname;
    reg [15:0] vec_mem [0:65535];

    // ------------------------------------------------------------------
    // One division through the start / valid / ack handshake, then measure and check it
    // ------------------------------------------------------------------
    task run_vec;
        input [7:0] x;
        input [7:0] y;
        input       verbose;
        integer t, lat, dd, exp_p, exp_l, tg;
        reg [7:0] got, exp_r;
        reg       res_ok, pass_ok, lat_ok;
        begin
            steps = 0;
            dcnt  = 0;
            ccnt  = 0;

            @(posedge clk); #1;
            a = x;  b = y;  start = 1'b1;
            @(posedge clk); #1;
            start = 1'b0;

            lat = -1;  t = 0;
            while (lat < 0 && t < TIMEOUT) begin
                @(posedge clk); #1;
                t = t + 1;
                if (valid) lat = t;
            end
            got = result;
            if (lat < 0) n_timeout = n_timeout + 1;

            exp_r = golden(x, y);
            exp_p = exp_passes(x, y);
            exp_l = exp_base_lat(x, y) + dcnt;
            tg    = classify(x, y, exp_r);

            dd      = dist(exp_r, got);
            res_ok  = (dd <= MAX_ULP);
            pass_ok = (steps == exp_p);
            lat_ok  = (lat == exp_l) && (dcnt <= 1) && !(is_special(x, y) && dcnt != 0);

            // per-tag statistics
            tag_n[tg]  = tag_n[tg] + 1;
            tag_it[tg] = tag_it[tg] + steps;
            if (steps > tag_imax[tg]) tag_imax[tg] = steps;
            if (lat > 0) begin
                tag_cyc[tg] = tag_cyc[tg] + lat;
                if (lat < tag_cmin[tg]) tag_cmin[tg] = lat;
                if (lat > tag_cmax[tg]) tag_cmax[tg] = lat;
                cyc_total = cyc_total + lat;
            end

            if (dd == 0)           n_exact = n_exact + 1;
            else if (res_ok)       n_near  = n_near + 1;
            if (!res_ok)           n_bad_res  = n_bad_res + 1;
            if (!pass_ok)          n_bad_pass = n_bad_pass + 1;
            if (!lat_ok)           n_bad_lat  = n_bad_lat + 1;
            if (!res_ok || !pass_ok || !lat_ok) begin
                n_bad_any   = n_bad_any + 1;
                tag_bad[tg] = tag_bad[tg] + 1;
                if (n_bad_any <= SHOW_FAILS)
                    $display("FAIL  a=%h b=%h [%0s] | result got=%h expected=%h (%0d step) | passes got=%0d exp=%0d | cycles got=%0d exp=%0d",
                             x, y, tag_name(tg), got, exp_r, dd, steps, exp_p, lat, exp_l);
            end

            if (verbose)
                $display("  %h / %h  [%0s]  result=%h (expected %h)  iters=%0d  corr=%0d  denorm=%0d  cycles=%0d  %s",
                         x, y, tag_name(tg), got, exp_r, steps, ccnt, dcnt, lat,
                         (res_ok && pass_ok && lat_ok) ? "ok" : "FAIL");

            if (LOG_CSV)
                $fwrite(fd, "%0d,%h,%h,%0s,%h,%h,%0d,%0d,%0d,%0d,%0d,%0d,%0d\n",
                        vec_idx, x, y, tag_name(tg), got, exp_r, dd, steps, ccnt, dcnt, lat,
                        EARLY_EXIT, CORRECTION);

            ack = 1'b1;
            @(posedge clk); #1;
            ack = 1'b0;
            vec_idx = vec_idx + 1;
        end
    endtask

    // ------------------------------------------------------------------
    // Main
    // ------------------------------------------------------------------
    integer ia, ib, k;

    initial begin
        vec_idx = 0; n_exact = 0; n_near = 0;
        n_bad_res = 0; n_bad_pass = 0; n_bad_lat = 0; n_bad_any = 0;
        cyc_total = 0; n_timeout = 0;
        for (k = 0; k < 6; k = k + 1) begin
            tag_n[k] = 0;  tag_cyc[k] = 0;  tag_cmin[k] = 1000000;  tag_cmax[k] = 0;
            tag_it[k] = 0; tag_imax[k] = 0; tag_bad[k] = 0;
        end

        if (MODE == 2) $readmemh("vectors.mem", vec_mem);

        fd = 0;
        if (LOG_CSV) begin
            $sformat(fname, "sweep_E%0d_C%0d.csv", EARLY_EXIT, CORRECTION);
            fd = $fopen(fname, "w");
            $fwrite(fd, "idx,a,b,tag,result,expected,err_steps,iters,corr_cycles,denorm_cycles,cycles,early_exit,correction\n");
        end

        $display("=== fp8_div sweep  EARLY_EXIT=%0d  CORRECTION=%0d  MODE=%0d  (allowed result error: %0d step) ===",
                 EARLY_EXIT, CORRECTION, MODE, MAX_ULP);

        #30;  rst_n = 1'b1;  #20;

        if (MODE == 0) begin
            for (ia = 0; ia < 256; ia = ia + 1)
                for (ib = 0; ib < 256; ib = ib + 1)
                    run_vec(ia[7:0], ib[7:0], 1'b0);
        end else if (MODE == 1) begin
            // ---------------- MODE 1: directed list (edit / add lines here) ----------------
            // run_vec(a, b, verbose);   a / b as FP8 E4M3 hex
            // divisor significand 1.000 to 1.875, dividend 1.75: iteration count vs divisor
            run_vec(8'h3E, 8'h38, 1'b1);   // b = 1.000  POW2_DIV
            run_vec(8'h3E, 8'h39, 1'b1);   // b = 1.125
            run_vec(8'h3E, 8'h3A, 1'b1);   // b = 1.250
            run_vec(8'h3E, 8'h3B, 1'b1);   // b = 1.375
            run_vec(8'h3E, 8'h3C, 1'b1);   // b = 1.500
            run_vec(8'h3E, 8'h3D, 1'b1);   // b = 1.625
            run_vec(8'h3E, 8'h3E, 1'b1);   // b = 1.750
            run_vec(8'h3E, 8'h3F, 1'b1);   // b = 1.875
            // one example per remaining tag
            run_vec(8'h4C, 8'h3C, 1'b1);   // NORMAL     6.0 / 1.5
            run_vec(8'h03, 8'h07, 1'b1);   // SUBNORMAL  sub / sub
            run_vec(8'h7E, 8'h01, 1'b1);   // OVERFLOW   448 / minsub
            run_vec(8'h08, 8'h3C, 1'b1);   // UNDERFLOW  minnorm / 1.5
            run_vec(8'h01, 8'h38, 1'b1);   // UNDERFLOW  minsub / 1.0
            run_vec(8'h38, 8'h00, 1'b1);   // SPECIAL    1 / 0
            run_vec(8'h00, 8'h38, 1'b1);   // SPECIAL    0 / 1
            run_vec(8'h7F, 8'h38, 1'b1);   // SPECIAL    NaN / 1
        end else begin
            for (k = 0; k < VEC_N; k = k + 1)
                run_vec(vec_mem[k][15:8], vec_mem[k][7:0], 1'b1);
        end

        #20;
        if (LOG_CSV) $fclose(fd);

        $display("-----------------------------------------------------------");
        $display("config      : EARLY_EXIT=%0d  CORRECTION=%0d  MODE=%0d", EARLY_EXIT, CORRECTION, MODE);
        $display("vectors     : %0d", vec_idx);
        $display("results     : %0d exact, %0d within %0d step, %0d wrong", n_exact, n_near, MAX_ULP, n_bad_res);
        $display("pass count  : %0d wrong", n_bad_pass);
        $display("latency     : %0d wrong, %0d timeouts", n_bad_lat, n_timeout);
        if (vec_idx > 0)
            $display("avg cycles  : %0d.%02d per division (all vectors)",
                     cyc_total / vec_idx, ((cyc_total % vec_idx) * 100) / vec_idx);
        $display("-- per tag: count | cycles avg / min / max | iterations avg / max | failing --");
        for (k = 0; k < 6; k = k + 1) begin
            if (tag_n[k] > 0)
                $display("[%0s]  n=%0d  cycles %0d.%02d / %0d / %0d  iters %0d.%02d / %0d  bad=%0d",
                         tag_name(k), tag_n[k],
                         tag_cyc[k] / tag_n[k], ((tag_cyc[k] % tag_n[k]) * 100) / tag_n[k],
                         tag_cmin[k], tag_cmax[k],
                         tag_it[k] / tag_n[k], ((tag_it[k] % tag_n[k]) * 100) / tag_n[k],
                         tag_imax[k], tag_bad[k]);
            else
                $display("[%0s]  n=0", tag_name(k));
        end
        if (LOG_CSV) $display("csv         : %0s", fname);
        if (n_bad_any == 0 && n_timeout == 0) $display("RESULT: PASS");
        else                                  $display("RESULT: FAIL");
        $finish;
    end

    // watchdog
    initial begin
        #400000000;
        $display("RESULT: FAIL (watchdog timeout)");
        $finish;
    end

endmodule
