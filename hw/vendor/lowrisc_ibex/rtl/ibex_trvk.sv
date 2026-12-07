// Copyright lowRISC contributors (OpenTitan project).
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0

`include "prim_assert.sv"

// Assumes a tagged capability load always arrives downstream as exactly two consecutive,
// uninterrupted 32-bit responses from a single, in-order requester.
//
// Which response may need a revocation lookup is decided from the request, not from the response
// data: the Ibex LSU sets the request tag on both word reads of a capability load and on no other
// read (ordinary loads clear it, capability stores are writes, and with CHERIoT disabled there are
// no capability accesses). The upper word (address bit 2 set) of a capability load
// carries the metadata the lookup needs, so it is always captured into a holding register in its
// arrival cycle instead of being passed upstream. The next cycle decides on the registered copy
// whether a lookup is needed, then passes the word upstream either right away or together with
// the lookup response. Every other response passes through with zero latency. Thus neither the
// upstream response valid nor the bitmap request depends combinationally on the read data, at the
// cost of one cycle per capability load.
module ibex_trvk #(
  // The number of outstanding transaction the IP supports
  parameter int unsigned NumOutstanding     = 32'd4,
  // The width of the meta memory byte address space used to store the revocation bits
  parameter int unsigned RevBitmapAddrWidth = 32'd11,
  // The base byte address of the meta SRAM holding the revocation bitmap
  parameter int unsigned RevBitmapBaseAddr  = 32'h0000_0000,
  // Enable ECC checking on the revocation bitmap memory port
  parameter bit          MemECC             = 1'b1
)(
  input  logic clk_i,
  input  logic rst_ni,

  // The base address of the (heap) memory where to be revocable capabilities point to
  input logic [31:0] heap_base_addr_i,

  // Upstream port
  input  logic        upstream_req_i,
  output logic        upstream_gnt_o,
  output logic        upstream_rvalid_o,
  input  logic        upstream_we_i,
  input  logic [3:0]  upstream_be_i,
  input  logic [31:0] upstream_addr_i,
  input  logic [31:0] upstream_wdata_i,
  input  logic [6:0]  upstream_wdata_intg_i,
  output logic [31:0] upstream_rdata_o,
  output logic [6:0]  upstream_rdata_intg_o,
  output logic        upstream_err_o,
  input  logic        upstream_tag_i,
  output logic        upstream_tag_o,

  // Downstream port
  output logic        downstream_req_o,
  input  logic        downstream_gnt_i,
  input  logic        downstream_rvalid_i,
  output logic        downstream_we_o,
  output logic [3:0]  downstream_be_o,
  output logic [31:0] downstream_addr_o,
  output logic [31:0] downstream_wdata_o,
  output logic [6:0]  downstream_wdata_intg_o,
  input  logic [31:0] downstream_rdata_i,
  input  logic [6:0]  downstream_rdata_intg_i,
  input  logic        downstream_err_i,
  output logic        downstream_tag_o,
  input  logic        downstream_tag_i,

  // Revocation bitmap memory port
  output logic        revbm_req_o,
  input  logic        revbm_gnt_i,
  input  logic        revbm_rvalid_i,
  output logic [31:0] revbm_addr_o,
  input  logic [31:0] revbm_rdata_i,
  input  logic [6:0]  revbm_rdata_intg_i,
  input  logic        revbm_err_i,

  // Error signals
  output logic revbm_data_intg_error_o,
  output logic revbm_device_error_o
);

  import ibex_cheriot_pkg::*;

  ///////////
  // Types //
  ///////////

  localparam int unsigned RevBitmapWordAddrWidth = RevBitmapAddrWidth - 32'd2;

  // Revocation bitmap word address type
  typedef logic [RevBitmapWordAddrWidth-1:0] revbm_addr_t;

  // Local capability metadata type to facilitate parsing of the fields.
  typedef struct packed {
    exp_t    exponent;
    cbound_t base;
    otype_t  otype;
    cperms_t cperms;
  } cap_meta_t;

  // Local downstream response type
  typedef struct packed {
    logic [31:0] data;
    logic [6:0]  intg;
    logic        tag;
    logic        err;
  } ds_rsp_t;

  // Request-time information recorded for every outstanding request, in request order
  typedef struct packed {
    logic hold;     // Upper word of a capability load: held for the lookup decision
    logic misalign; // Address bit 2: upper word of a 64-bit-aligned pair
  } req_info_t;


  /////////////
  // Signals //
  /////////////

  // Signals connecting the request to the request information store.
  logic      align_fork_valid;
  logic      align_fork_ready;
  req_info_t req_info_in;

  // Request information store output, belongs to the oldest response not yet popped
  req_info_t req_info_out;
  logic      req_info_out_valid;

  // Pointer store signals
  logic [31:0] ptr_storage_q;
  logic        ptr_storage_valid_q;
  logic        ptr_storage_enable;

  // Downstream response store output
  ds_rsp_t downstream_rsp_in;
  ds_rsp_t downstream_rsp_out;
  logic    downstream_rsp_out_valid;
  logic    downstream_rsp_wready;
  logic    unused_downstream_rsp_wready;

  // The oldest response leaves the store, either upstream or into the holding register
  logic    rsp_pop;
  logic    rsp_pass;

  // Holding register for the upper word of a capability load
  ds_rsp_t held_rsp_q;
  logic    held_valid_q;
  logic    held_capture;
  logic    held_release;

  // The response presented upstream
  ds_rsp_t upstream_rsp;

  // Base (address) calculation
  cap_meta_t    cap_meta;
  logic         unused_cap_meta;
  logic         is_sealing_cap;
  logic [32:0]  cap_base_33;
  logic         unused_cap_base_33;
  logic [31:0]  cap_base;
  cbound_t      addr_mid;
  cap_cor_t     cap_correction;
  logic         unused_cap_correction;

  // Revocation bitmap addressing
  logic [31:0] revbm_cap_addr;
  logic [31:0] revbm_bit_addr;
  logic [ 4:0] revbm_bit_select;
  revbm_addr_t revbm_addr;
  logic        revbm_out_of_range;

  // Revocation bitmap signals
  logic revbm_req_required;
  logic revbm_outstanding_q;
  logic revbm_revoked;

  // Bitmap response ECC signals
  logic [1:0] revbm_rsp_data_intg_error;


  //////////////////////////////////////
  // Upstream to Downstream Intercept //
  //////////////////////////////////////

  // Both the downstream port and the request information store need to handshake for the stream
  // to advance. They do so in the same cycle: the store is only written with the downstream
  // handshake. A stream_fork would record a handshake of the store alone and rely on
  // upstream_req_i staying asserted until the grant. But the LSU withdraws a request that is
  // killed by an imprecise bus error before its grant (see ibex_load_store_unit). With a fork, the
  // next request would get the request information of the withdrawn one, which can skip the
  // revocation check of a capability load. The store is never full on a request (at most two
  // accesses are outstanding), so this is cycle-identical to the fork otherwise.
  assign downstream_req_o = upstream_req_i & align_fork_ready;
  assign align_fork_valid = upstream_req_i & downstream_gnt_i;
  assign upstream_gnt_o   = upstream_req_i & downstream_gnt_i & align_fork_ready;

  // Forward OBI payload between upstream and downstream
  assign downstream_we_o         = upstream_we_i;
  assign downstream_be_o         = upstream_be_i;
  assign downstream_addr_o       = upstream_addr_i;
  assign downstream_wdata_o      = upstream_wdata_i;
  assign downstream_wdata_intg_o = upstream_wdata_intg_i;
  assign upstream_rdata_o        = upstream_rsp.data;
  assign upstream_rdata_intg_o   = upstream_rsp.intg;
  assign upstream_err_o          = upstream_rsp.err;

  // Forward upstream to downstream CHERIoT tag without changes
  assign downstream_tag_o = upstream_tag_i;

  // Tag handling; always return tag except if we do a revocation bitmap lookup. A bitmap response
  // only arrives while the held word is presented upstream (see `RevbmRspOnlyWhenOutstanding_A`).
  assign upstream_tag_o = (revbm_rvalid_i ? !revbm_revoked : 1'b1) & upstream_rsp.tag;

  // Ibex requests both words of a capability load as reads with the request tag set, and only
  // those. The upper word is the second response of the pair and carries the metadata.
  assign req_info_in = '{
    hold:     !upstream_we_i && upstream_tag_i && upstream_addr_i[2],
    misalign: upstream_addr_i[2]
  };

  // Request information store. Entries are consumed in response order when the response leaves
  // the response store, so the head always belongs to the oldest response not yet popped. The
  // store is not pass-through: a response arrives at the earliest one cycle after its request, so
  // the head always comes from flops.
  prim_fifo_sync #(
    .Width($bits(req_info_t)),
    .Pass(1'b0),
    .Depth(NumOutstanding),
    .NeverClears(1'b1),
    .Secure(1'b0)
  ) u_prim_fifo_sync_align (
    .clk_i,
    .rst_ni,
    .clr_i   (1'b0),
    .wvalid_i(align_fork_valid),
    .wready_o(align_fork_ready),
    .wdata_i (req_info_in),
    .rvalid_o(req_info_out_valid),
    .rready_i(rsp_pop),
    .rdata_o (req_info_out),
    .full_o  (),
    .depth_o (),
    .err_o   ()
  );


  ///////////////////
  // Pointer Store //
  ///////////////////

  // Pointer valid store. Pointer, `ptr` refers here to the lower word of a capability, which
  // corresponds to the C pointer. The 32-bit OBI interconnect first passes the pointer, which
  // is stored in `ptr_storage_q` with a valid signal in `ptr_storage_valid_q`. The lower word
  // passes upstream without delay, so the pointer is in place when the upper word is decided.

  // Pointer buffer could be filled iff tag valid & 64-bit aligned.
  assign ptr_storage_enable = downstream_rsp_out.tag && !req_info_out.misalign &&
                              req_info_out_valid;

  // Pointer store
  always_ff @(posedge clk_i or negedge rst_ni) begin : proc_pointer_store
    if(!rst_ni) begin
      ptr_storage_q <= '0;
    end else begin
      if (rsp_pass && ptr_storage_enable) begin
        ptr_storage_q <= downstream_rsp_out.data;
      end
    end
  end

  // Pointer valid store. It must stay valid while the upper word is held (nothing passes upstream
  // then) and is dropped when the held word leaves, as the original upper word handshake did.
  always_ff @(posedge clk_i or negedge rst_ni) begin : proc_pointer_valid_store
    if(!rst_ni) begin
      ptr_storage_valid_q <= 1'b0;
    end else begin
      if (rsp_pass) begin
        ptr_storage_valid_q <= ptr_storage_enable;
      end else if (held_release) begin
        ptr_storage_valid_q <= 1'b0;
      end
    end
  end


  //////////////////////////////////
  // Downstream Response Latching //
  //////////////////////////////////

  assign downstream_rsp_in = '{
    data: downstream_rdata_i,
    intg: downstream_rdata_intg_i,
    tag:  downstream_tag_i,
    err:  downstream_err_i
  };

  // Downstream response store. Pass-through, so a response that is not held goes upstream in its
  // arrival cycle. It buffers the responses that arrive while an older word is held. A response
  // only leaves it together with its request information entry, and a request is only accepted if
  // that store has room, so at most NumOutstanding responses can be in here and it never overflows
  // (the held word has left both stores already).
  prim_fifo_sync #(
    .Width($bits(ds_rsp_t)),
    .Pass(1'b1),
    .Depth(NumOutstanding),
    .NeverClears(1'b1),
    .Secure(1'b0)
  ) u_prim_fifo_ds_rsp_store (
    .clk_i,
    .rst_ni,
    .clr_i   (1'b0),
    .wvalid_i(downstream_rvalid_i),
    .wready_o(downstream_rsp_wready),
    .wdata_i (downstream_rsp_in),
    .rvalid_o(downstream_rsp_out_valid),
    .rready_i(!held_valid_q),
    .rdata_o (downstream_rsp_out),
    .full_o  (),
    .depth_o (),
    .err_o   ()
  );

  // The oldest response leaves the store unless an older word is held, which keeps the responses
  // in order. Whether it is held is known from its request, never from its data.
  assign rsp_pop      = downstream_rsp_out_valid && !held_valid_q;
  assign held_capture = rsp_pop &&  req_info_out.hold;
  assign rsp_pass     = rsp_pop && !req_info_out.hold;


  //////////////////////
  // Holding Register //
  //////////////////////

  // The upper word of a capability load is never presented upstream in its arrival cycle. It is
  // captured here, so the lookup decision and the bitmap request are taken on registered data. The
  // lower word has already been passed upstream, so the LSU sees the first response of the pair in
  // time and waits for the second one, as it does during a lookup.
  always_ff @(posedge clk_i or negedge rst_ni) begin : proc_held_rsp
    if (!rst_ni) begin
      held_rsp_q <= '0;
    end else if (held_capture) begin
      held_rsp_q <= downstream_rsp_out;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : proc_held_valid
    if (!rst_ni) begin
      held_valid_q <= 1'b0;
    end else if (held_capture) begin
      held_valid_q <= 1'b1;
    end else if (held_release) begin
      held_valid_q <= 1'b0;
    end
  end

  // The held word leaves with the bitmap response if a lookup was issued, otherwise as soon as it
  // is known that none is needed, which is the cycle after its capture.
  assign held_release = held_valid_q &&
                        (revbm_outstanding_q ? revbm_rvalid_i : !revbm_req_required);

  // A held word goes first, it is older than anything in the response store.
  assign upstream_rvalid_o = held_release || rsp_pass;
  assign upstream_rsp      = held_valid_q ? held_rsp_q : downstream_rsp_out;


  ////////////////////////////////
  // Bitmap Address Calculation //
  ////////////////////////////////

  // Only the held upper word is decoded, it carries all metadata of the capability.
  assign cap_meta = '{
    base:     held_rsp_q.data[8:0],
    exponent: cheriot_expand_exp(held_rsp_q.data[21:18]),
    otype:    held_rsp_q.data[24:22],
    cperms:   held_rsp_q.data[30:25]
  };

  // Not all fields are used
  assign unused_cap_meta = ^{cap_meta.otype, cap_meta.cperms[5]};

  // Check if cap is sealing cap
  assign is_sealing_cap = cheriot_is_sealing_cap(cap_meta.cperms);

  // Extract the middle field from the pointer, bounds depend on exponent, width fixed
  assign addr_mid = cbound_t'(ptr_storage_q >> cap_meta.exponent);

  // Fetch the correction values, we are only interested in the base correction value (1 bit)
  // top-related inputs are set to zero, top-related outputs ignored
  assign cap_correction = cheriot_compute_corrections('0, cap_meta.base, addr_mid);

  // Calculate the base address of the capability as a 33-bit value
  assign cap_base_33 = cheriot_expand_bound33(cap_meta.base,
                                              cheriot_get_base_correction(cap_correction),
                                              cap_meta.exponent, ptr_storage_q);

  // We don't need the correction bits corresponding to the top address
  assign unused_cap_correction = ^cap_correction;

  // The MSB is unused in our case
  assign {unused_cap_base_33, cap_base} = cap_base_33;

  // Address in the revocation bitmap
  assign revbm_cap_addr = cap_base - heap_base_addr_i;

  // Bit address in the revocation bitmap (every bit corresponds to one 64-bit capability)
  assign revbm_bit_addr = revbm_cap_addr >> $clog2(64/8);

  // Word address of the revocation bitmap
  assign revbm_addr = revbm_bit_addr[RevBitmapWordAddrWidth+$clog2(32)-1:$clog2(32)];

  // Bit select
  assign revbm_bit_select = revbm_bit_addr[$clog2(32)-1:0];

  // Capability base is outside of the bitmap range
  assign revbm_out_of_range = |(revbm_bit_addr[31:RevBitmapWordAddrWidth+$clog2(32)]);


  //////////////////////
  // Bitmap Interface //
  //////////////////////

  // We have loaded valid capability pointer, now we hold valid metadata, not a sealing cap,
  // and are pointing into the revocation bitmap. Only flops feed this decision.
  assign revbm_req_required = !is_sealing_cap     && // Not sealing cap
                              ptr_storage_valid_q && // The pointer stored is valid
                              held_rsp_q.tag      && // We are looking at a capability
                              held_valid_q        && // Upper word of a capability load is held
                              !revbm_out_of_range;   // We hit the heap range

  // Assemble read-only request
  assign revbm_req_o  = revbm_req_required && !revbm_outstanding_q;
  assign revbm_addr_o = RevBitmapBaseAddr +
                         {{32 - RevBitmapWordAddrWidth - 2{1'b0}}, revbm_addr, 2'b00};

  // Is the current capability marked as revoked?
  assign revbm_revoked = revbm_rdata_i[revbm_bit_select] || revbm_err_i ||
                         (|revbm_rsp_data_intg_error);

  // Did we receive a device error?
  assign revbm_device_error_o = revbm_rvalid_i && revbm_err_i;

  // Check the bitmap response data integrity
  if (MemECC) begin : gen_revbm_intg_check
    prim_secded_inv_39_32_dec u_prim_secded_inv_39_32_dec_bm_rsp_data (
      .data_i    ({revbm_rdata_intg_i, revbm_rdata_i}),
      .data_o    (),
      .syndrome_o(),
      .err_o     (revbm_rsp_data_intg_error)
    );

    // Mask response integrity error if response is not being handshaked
    assign revbm_data_intg_error_o = revbm_rvalid_i && (|revbm_rsp_data_intg_error);
  end else begin : gen_no_revbm_intg_check
    logic unused_revbm_rdata_intg;
    assign unused_revbm_rdata_intg = ^revbm_rdata_intg_i;

    assign revbm_rsp_data_intg_error = 2'b00;
    assign revbm_data_intg_error_o   = 1'b0;
  end

  // One outstanding request; its response releases the held word in the same cycle
  always_ff @(posedge clk_i or negedge rst_ni) begin : proc_rev_req_store
    if(!rst_ni) begin
      revbm_outstanding_q <= 1'b0;
    end else begin
      if (revbm_rvalid_i) begin
        revbm_outstanding_q <= 1'b0;
      end else if (revbm_req_o && revbm_gnt_i) begin
        revbm_outstanding_q <= 1'b1;
      end
    end
  end

  // downstream_rsp_wready is only used for the assertion
  assign unused_downstream_rsp_wready = downstream_rsp_wready;

  ////////////////
  // Assertions //
  ////////////////

  // The request information store never holds back a request (see the request handshake above).
  `ASSERT(AlignStoreReadyOnReq_A, upstream_req_i |-> align_fork_ready)
  // Every response in the response store has its request information available.
  `ASSERT(ReqInfoValidOnRsp_A, downstream_rsp_out_valid |-> req_info_out_valid)
  // The downstream response store never overflows.
  `ASSERT(DsRspFifoNoOverflow_A, downstream_rvalid_i |-> downstream_rsp_wready)
  // No unsolicited bitmap response; this is what keeps `upstream_tag_o` safe.
  `ASSERT(RevbmRspOnlyWhenOutstanding_A, revbm_rvalid_i |-> revbm_outstanding_q)
  // A lookup only ever belongs to a held word, and the word stays held until its response.
  `ASSERT(RevbmOutstandingOnlyWhenHeld_A, revbm_outstanding_q |-> held_valid_q)
  `ASSERT(RevbmReqOnlyWhenHeld_A, revbm_req_o |-> held_valid_q)
  // A word is never captured into an occupied holding register.
  `ASSERT(HeldNoOverwrite_A, held_capture |-> !held_valid_q)
  // Only the upper word of a 64-bit-aligned pair is held.
  `ASSERT(HeldOnlyUpperWord_A, held_capture |-> req_info_out.misalign)
  // The held word is not presented in its capture cycle, but in the next one unless a lookup is
  // needed; while it is held nothing younger is presented.
  `ASSERT(HeldNotOnCapture_A, held_capture |-> !upstream_rvalid_o)
  `ASSERT(HeldNoLookupNextCycle_A, held_valid_q && !revbm_req_required && !revbm_outstanding_q |->
                                   upstream_rvalid_o)
  `ASSERT(HeldInOrder_A, held_valid_q && upstream_rvalid_o |-> held_release && !rsp_pass)
  // The pointer of the held capability stays in place until the held word has been decided.
  `ASSERT(PtrStableWhileHeld_A, held_valid_q && !held_release |=>
                                $stable(ptr_storage_q) && $stable(ptr_storage_valid_q))
  // OBI request stability on the bitmap port.
  `ASSERT(RevbmReqStable_A, revbm_req_o && !revbm_gnt_i |=> revbm_req_o && $stable(revbm_addr_o))
  `ASSERT_INIT(RevBitmapWordAddrWidthRange_A, RevBitmapWordAddrWidth inside {[1:26]})
  `ASSERT_INIT(RevBitmapBaseAddrAligned_A, RevBitmapBaseAddr[1:0] == 2'b00)
  `ASSERT(HeapBaseAligned_A, heap_base_addr_i[2:0] == 3'b0)

endmodule
