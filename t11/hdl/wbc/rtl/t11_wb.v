//
// T-11 (1807BM1) synchronous model with Wishbone interface
//______________________________________________________________________________
//
// Wraps the pin-level `t11` core into a classic Wishbone B4 master. The
// T-11 multiplexed bus protocol is translated as follows:
//
//  - address phase (RAS asserted, CAS negated): the address is latched from
//    the multiplexed A/D output
//  - data phase (RAS, CAS and PI asserted): one Wishbone cycle is run,
//      * read/fetch  (WB_N = 11) - wbm_we_o = 0, wbm_sel_o = 11
//      * write       (WB_N != 11) - wbm_we_o = 1, wbm_sel_o = {WB1, WB0},
//                                   wbm_dat_o is the A/D output
//    the core READY input is held low until wbm_ack_i, then the read data
//    is registered and presented to the core
//  - interrupt acknowledge (SEL = 10): the core runs this cycle with fixed
//    timing (RAS is asserted for a single clock and READY is not sampled),
//    so the cycle cannot be stalled. The vector is passed to the core
//    combinationally from wbi_dat_i[7:0]. wbi_stb_o is asserted for the whole
//    time SEL = 10, i.e. one clock before RAS and during it, so a vector
//    source with one clock latency (like the wbc_vic) has the vector ready
//    when the core takes it. It is asserted only for a request with an
//    external vector (t11_virq latched by the core), see below
//  - refresh and DMA grant (SEL = 01 / 11) are ignored
//
// Reset (vm_dclo, "DC low"). The T-11 core deadlocks in its start sequence if DCLO catches it while it runs
// the microcoded DRAM refresh task: that task needs CAS, the core issues no CAS while its BCLR output is
// asserted, and BCLR is cleared only by the microcode that follows the refresh task. Two implementations of
// the workaround are selected at compile time:
//
//  default (no define): cold restart at once, RAS and CAS are not used (with SRAM there is no DRAM to
//      refresh). DCLO aborts the bus cycle in progress (wbm_cyc_o is negated while vm_dclo is asserted).
//      The restart is supervised: after vm_dclo is released the core has to clear BCLR (vm_init) within
//      RESTART_CLKS clocks (the normal start takes about 300), otherwise another DCLO pulse of 8 clocks is
//      given to the core, until it starts. The supervision is armed only after a DCLO, so the long BCLR pulse
//      of a RESET instruction is never taken for a deadlock.
//
//  `define T11_WB_DCLO_HOLDOFF: DCLO is held off until the bus cycle is over. The request is latched and
//      applied to the core only in the first clocks after a bus cycle has ended (RAS and CAS negated for 1..3
//      clocks), when the next cycle is farthest away (waiting for an idle bus alone is not enough, a DCLO late
//      in the idle gap deadlocks the core as well), or after 255 clocks of waiting. It is held for at least 8
//      clocks and released when vm_dclo is released. The bus cycle in progress is not aborted. The reset is
//      delayed by a few bus cycles, a DCLO pulse shorter than that is not lost. This variant is only a partial
//      workaround: in the pin-level scan of DCLO arrival phases it left 0 of 30 phases stuck with a `BR .` loop
//      but 4 of 30 with the T-11 test program (the default variant: 0 of 30 in both).
//
// Interrupt inputs are the T-11 native ones (all active high):
//    t11_halt    - supervisor exception (HLT)
//    t11_pf      - power fail (PF)
//    t11_virq    - vectored interrupt request (VEC), vector read by wbi_*
//    t11_cp      - coded interrupt priority/vector request (CP3-CP0)
//    t11_bsel    - start address selector (sampled during DCLO)
//
// The wbm_ios_o output is set for addresses in the upper 8K I/O page
// (adr[15:13] = 111).
//______________________________________________________________________________
//
module t11_wb
#(parameter
   RESTART_CLKS = 2048           // clocks after DCLO to wait for the core to clear BCLR before another DCLO
)
(
   input          vm_clk_p,      // positive edge clock
   input          vm_clk_n,      // negative edge clock
                                 //
   output         vm_init,       // peripheral reset output
   input          vm_dclo,       // processor reset
                                 //
   input          t11_halt,      // halt mode interrupt
   input          t11_pf,        // power fail notification
   input          t11_virq,      // vectored interrupt request
   input  [3:0]   t11_cp,        // coded interrupt priority
   input  [2:0]   t11_bsel,      // start address selector
                                 //
   output         wbm_ios_o,     // master wishbone I/O select
   output [15:0]  wbm_adr_o,     // master wishbone address
   output [15:0]  wbm_dat_o,     // master wishbone data output
   input  [15:0]  wbm_dat_i,     // master wishbone data input
   output         wbm_cyc_o,     // master wishbone cycle
   output         wbm_we_o,      // master wishbone direction
   output [1:0]   wbm_sel_o,     // master wishbone byte selection
   output         wbm_stb_o,     // master wishbone strobe
   input          wbm_ack_i,     // master wishbone acknowledgement
                                 //
   input  [15:0]  wbi_dat_i,     // interrupt vector input (bits 7:0 used)
   output         wbi_stb_o      // interrupt vector strobe (SEL = 10)
);

//______________________________________________________________________________
//
wire           bclr_n;
wire  [15:0]   ad_out;
wire  [1:0]    sel;
wire  [1:0]    wb_n;
wire           ras_n, cas_n, pi;
wire  [15:0]   ad_in;
wire           ready;

reg   [15:0]   adr;                    // latched address
reg   [15:0]   dat;                    // read data register
reg            done;                   // data phase completed

wire           addr_ph, data_ph, int_ph;
wire           wbm_ack;

//______________________________________________________________________________
//
assign addr_ph = ~ras_n & cas_n;
assign data_ph = ~ras_n & ~cas_n & pi & ~sel[1];
assign int_ph  = addr_ph & sel[1] & ~sel[0];

wire           cyc_abort;              // DCLO aborts the bus cycle (see below)

assign wbm_cyc_o = data_ph & ~done & ~cyc_abort;
assign wbm_stb_o = wbm_cyc_o;
assign wbm_ack   = wbm_stb_o & wbm_ack_i;
assign wbm_we_o  = ~(wb_n[0] & wb_n[1]);
assign wbm_sel_o = wbm_we_o ? ~wb_n : 2'b11;
assign wbm_adr_o = adr;
assign wbm_dat_o = ad_out;
assign wbm_ios_o = &adr[15:13];

//
// The core runs the interrupt acknowledge cycle (SEL = 10) for every interrupt, also for the requests with
// the internal vector (VEC = 0, for example a timer), and ignores the vector then. A vector source that is
// strobed by such a cycle would acknowledge, and lose, its own pending request: the cycle was not for it.
// So the vector strobe is given only if the core latched an external vector request (VEC = 1). The core
// latches the pins CP and VEC when it decides to look at them, which is several bus cycles before the
// acknowledge cycle, and the pins can change in between (a request with a higher priority, or any request,
// arrives): only the register of the core itself tells what it is going to do, so t11 gives it as pin_vlat.
// (An earlier version sampled the pin while PI was high; that is wrong when the pin changes after the latch.)
//
wire           vlat;                   // the core latched an external vector request

assign wbi_stb_o = sel[1] & ~sel[0] & vlat;        // starts one clock before RAS

assign vm_init   = ~bclr_n;

//
// The core samples READY on the non-T4 phases, the cycle is
// stalled until the slave acknowledges it
//
assign ready     = ~wbm_stb_o;
assign ad_in     = sel[1] ? {8'h00, wbi_dat_i[7:0]} : dat;

//______________________________________________________________________________
//
`ifdef T11_WB_DCLO_HOLDOFF
//
// DCLO hold-off: apply the reset to the core only right after a bus cycle
//
reg            dclo_cpu = 1'b1;        // reset applied to the core
reg            dclo_req = 1'b0;        // a request is waiting for the bus
reg   [3:0]    dclo_hold = 4'd8;       // minimal width of the reset, in clocks
reg   [2:0]    idle_cnt = 3'd0;        // clocks with the bus idle, saturates at 7
reg   [7:0]    dclo_wait = 8'd0;       // clocks the request is waiting
assign         cyc_abort = 1'b0;

always @(posedge vm_clk_p)
begin
   if (ras_n & cas_n)
   begin
      if (idle_cnt != 3'd7)
         idle_cnt <= idle_cnt + 1'b1;
   end
   else
      idle_cnt <= 3'd0;

   if (dclo_cpu)
   begin
      dclo_wait <= 8'd0;
      if (dclo_hold != 4'd0)
         dclo_hold <= dclo_hold - 1'b1;
      else
         if (~vm_dclo)
            dclo_cpu <= 1'b0;
   end
   else
   begin
      if (vm_dclo)
         dclo_req <= 1'b1;
      if (vm_dclo | dclo_req)
      begin
         if (dclo_wait != 8'hFF)
            dclo_wait <= dclo_wait + 1'b1;
         if (((idle_cnt >= 3'd1) & (idle_cnt <= 3'd3)) | (dclo_wait == 8'hFF))
         begin
            dclo_cpu  <= 1'b1;
            dclo_hold <= 4'd8;
            dclo_req  <= 1'b0;
         end
      end
   end
end

`else
//
// Supervised cold restart
//
reg   [11:0]   rs_cnt = 12'd0;         // clocks since DCLO was released, BCLR still asserted
reg            rs_arm = 1'b0;          // armed by a DCLO, disarmed when the core has started
reg   [3:0]    rs_pulse = 4'd0;        // an extra DCLO pulse is being given
wire           dclo_cpu = vm_dclo | (rs_pulse != 4'd0);
assign         cyc_abort = vm_dclo;

always @(posedge vm_clk_p)
begin
   if (vm_dclo)
   begin
      rs_arm   <= 1'b1;
      rs_cnt   <= 12'd0;
      rs_pulse <= 4'd0;
   end
   else
   begin
      if (rs_pulse != 4'd0)
      begin
         rs_pulse <= rs_pulse - 1'b1;
         rs_cnt   <= 12'd0;
      end
      else
         if (rs_arm)
         begin
            if (bclr_n)
               rs_arm <= 1'b0;                              // the core has started
            else
               if (rs_cnt >= RESTART_CLKS)
               begin
                  rs_cnt   <= 12'd0;
                  rs_pulse <= 4'd8;                         // cold restart once more
               end
               else
                  rs_cnt <= rs_cnt + 1'b1;
         end
   end
end
`endif

//______________________________________________________________________________
//
always @(posedge vm_clk_p)
begin
   //
   // Address is valid at A/D output until CAS is asserted
   //
   if (addr_ph)
      adr <= ad_out;

   if (~data_ph | cyc_abort)
      done <= 1'b0;
   else
      if (wbm_ack)
         done <= 1'b1;

   if (wbm_ack)
      dat <= wbm_dat_i;

end

//______________________________________________________________________________
//
t11 cpu
(
   .pin_clk_p(vm_clk_p),         // processor clock, positive
   .pin_clk_n(vm_clk_n),         // processor clock, negative
   .pin_dclo(dclo_cpu),           // processor power-up
   .pin_bclr_n(bclr_n),          // bus clear
                                 //
   .pin_ad_in(ad_in),            // bus input
   .pin_ad_out(ad_out),          // bus output
   .pin_sel(sel),                // select output flag
   .pin_wb_n(wb_n),              // read/write low/high byte
   .pin_ready(ready),            // bus ready
                                 //
   .pin_ras_n(ras_n),            //
   .pin_cas_n(cas_n),            //
   .pin_pi(pi),                  // priority input strobe
   .pin_vlat(vlat),              // the VEC latched by the core
                                 //
   .pin_hlt_n(~t11_halt),        // supervisor exception requests
   .pin_pf_n(~t11_pf),           // power fail notification
   .pin_vec_n(~t11_virq),        // vectored interrupt request
   .pin_cp_n(~t11_cp),           // coded interrupt priority
   .pin_bsel(t11_bsel)           // start address selector
);

endmodule
