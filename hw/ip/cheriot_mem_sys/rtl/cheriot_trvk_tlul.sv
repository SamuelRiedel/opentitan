// Copyright lowRISC contributors (OpenTitan project).
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0

// TL-UL wrapper of the TRVK revocation filter (`cheriot_trvk_core`).
// Assumes a tagged capability load always arrives downstream as exactly two consecutive,
// uninterrupted 32-bit responses from a single, in-order requester.
//
// Every downstream response is registered before the TRVK core sees it. The core derives the
// response valid and the bitmap request from the response data, so without the register stage the
// read data of a cycle would reach the upstream response valid and the bitmap request in the same
// cycle. With it, every handshake that leaves this module comes from flops, at the cost of one
// cycle of latency per response; the two-entry stage keeps the full response throughput.
module cheriot_trvk_tlul #(
  // The number of outstanding TL transaction the IP supports
  parameter int unsigned NumOutstanding     = 32'd4,
  // The size of the revocation bitmap in bytes; bases beyond it have no revocation bit
  parameter int unsigned RevBitmapSizeBytes = 32'd3072,
  // The base byte address of the meta SRAM holding the revocation bitmap
  parameter int unsigned RevBitmapBaseAddr  = 32'h0000_0000
)(
  input  logic clk_i,
  input  logic rst_ni,

  // The base address of the (heap) memory where to be revocable capabilities point to
  input  logic [31:0] heap_base_addr_i,

  // Upstream port
  input  tlul_pkg::tl_h2d_t upstream_tl_i,
  input  logic              upstream_tag_i,
  output tlul_pkg::tl_d2h_t upstream_tl_o,
  output logic              upstream_tag_o,

  // Downstream port
  output tlul_pkg::tl_h2d_t downstream_tl_o,
  output logic              downstream_tag_o,
  input  tlul_pkg::tl_d2h_t downstream_tl_i,
  input  logic              downstream_tag_i,

  // Revocation bitmap memory port
  output tlul_pkg::tl_h2d_t revbm_tl_o,
  input  tlul_pkg::tl_d2h_t revbm_tl_i,

  // Error signals
  output logic revbm_data_intg_error_o,
  output logic revbm_rsp_intg_error_o,
  output logic revbm_device_error_o
);

  ///////////
  // Types //
  ///////////

  // Size of a full-word access
  localparam int unsigned                WordSizeInt = $clog2(top_pkg::TL_DBW);
  localparam logic [top_pkg::TL_SZW-1:0] WordSize    = top_pkg::TL_SZW'(WordSizeInt);

  // Downstream response payload as held by the response register stage: the TL-UL D channel
  // without its handshake, and the capability tag that comes with it
  typedef struct packed {
    tlul_pkg::tl_d_op_e         d_opcode;
    logic [2:0]                 d_param;
    logic [top_pkg::TL_SZW-1:0] d_size;
    logic [top_pkg::TL_AIW-1:0] d_source;
    logic [top_pkg::TL_DIW-1:0] d_sink;
    logic [top_pkg::TL_DW-1:0]  d_data;
    tlul_pkg::tl_d_user_t       d_user;
    logic                       d_error;
    logic                       tag;
  } ds_rsp_t;


  /////////////
  // Signals //
  /////////////

  // Signals connecting the upstream-to-downstream (request) fork to the downstream port
  logic us2ds_fork_valid;
  logic us2ds_ready;

  // Signals connecting the downstream-to-upstream (response) join to the upstream port
  logic ds2us_join_ready;
  logic ds2us_valid;

  // Revocation bitmap signals
  logic        revbm_req_valid;
  logic [31:0] revbm_req_addr;
  logic        revbm_rsp_ready;
  logic        revbm_rsp_malformed;
  logic        revbm_rsp_err;

  // Bitmap response integrity error
  logic revbm_rsp_intg_error;

  // Bitmap response fields the lookup does not use
  logic unused_revbm_rsp;

  // Downstream tag, dropped on an errored response
  logic downstream_tag;

  // Downstream response register stage
  logic    ds_rsp_wready;
  ds_rsp_t ds_rsp_in;
  ds_rsp_t ds_rsp_q;
  logic    ds_rsp_valid_q;


  //////////////////////////
  // Protocol-Independent //
  //////////////////////////

  // A TL-UL response always carries data integrity
  cheriot_trvk_core #(
    .NumOutstanding    (NumOutstanding),
    .RevBitmapSizeBytes(RevBitmapSizeBytes),
    .RevBitmapBaseAddr (RevBitmapBaseAddr),
    .MemECC            (1'b1)
  ) u_cheriot_trvk_core (
    .clk_i,
    .rst_ni,
    .heap_base_addr_i,
    .upstream_req_valid_i   (upstream_tl_i.a_valid),
    .upstream_req_ready_o   (us2ds_ready),
    .upstream_req_misalign_i(upstream_tl_i.a_address[2]),
    .upstream_tag_i,
    .upstream_rsp_valid_o   (ds2us_valid),
    .upstream_rsp_ready_i   (upstream_tl_i.d_ready),
    .upstream_tag_o,
    .downstream_req_valid_o (us2ds_fork_valid),
    .downstream_req_ready_i (downstream_tl_i.a_ready),
    .downstream_tag_o,
    .downstream_rsp_valid_i (ds_rsp_valid_q),
    .downstream_rsp_ready_o (ds2us_join_ready),
    .downstream_rsp_data_i  (ds_rsp_q.d_data),
    .downstream_tag_i       (downstream_tag),
    .revbm_req_valid_o      (revbm_req_valid),
    .revbm_req_ready_i      (revbm_tl_i.a_ready),
    .revbm_req_addr_o       (revbm_req_addr),
    .revbm_rsp_valid_i      (revbm_tl_i.d_valid),
    .revbm_rsp_ready_o      (revbm_rsp_ready),
    .revbm_rsp_data_i       (revbm_tl_i.d_data),
    .revbm_rsp_data_intg_i  (revbm_tl_i.d_user.data_intg),
    .revbm_rsp_err_i        (revbm_rsp_err),
    .revbm_data_intg_error_o
  );


  /////////////////////////////////////
  // Downstream Response Registering //
  /////////////////////////////////////

  assign ds_rsp_in = '{
    d_opcode: downstream_tl_i.d_opcode,
    d_param:  downstream_tl_i.d_param,
    d_size:   downstream_tl_i.d_size,
    d_source: downstream_tl_i.d_source,
    d_sink:   downstream_tl_i.d_sink,
    d_data:   downstream_tl_i.d_data,
    d_user:   downstream_tl_i.d_user,
    d_error:  downstream_tl_i.d_error,
    tag:      downstream_tag_i
  };

  // Not pass-through, so the core only ever sees a registered response and its ready only reaches
  // the downstream port through the stage. Two entries accept a response every cycle while the
  // core takes one every cycle. The core also holds the stage's head while it waits for a bitmap
  // lookup; the downstream port is then back-pressured, as it was by the core directly before.
  prim_fifo_sync #(
    .Width($bits(ds_rsp_t)),
    .Pass(1'b0),
    .Depth(32'd2),
    .NeverClears(1'b1),
    .Secure(1'b0)
  ) u_prim_fifo_sync_ds_rsp (
    .clk_i,
    .rst_ni,
    .clr_i   (1'b0),
    .wvalid_i(downstream_tl_i.d_valid),
    .wready_o(ds_rsp_wready),
    .wdata_i (ds_rsp_in),
    .rvalid_o(ds_rsp_valid_q),
    .rready_i(ds2us_join_ready),
    .rdata_o (ds_rsp_q),
    .full_o  (),
    .depth_o (),
    .err_o   ()
  );


  //////////////////////////////////////
  // Upstream to Downstream Intercept //
  //////////////////////////////////////

  // An errored response carries no capability: its word is neither stored as the pointer nor
  // looked up, and it is returned untagged.
  assign downstream_tag = ds_rsp_q.tag && !ds_rsp_q.d_error;

  // Forward the TL request payload downstream and the registered response payload upstream, only
  // intercept handshaking
  always_comb begin : proc_tl_us_ds_connect
    downstream_tl_o          = upstream_tl_i;
    upstream_tl_o            = tlul_pkg::TL_D2H_DEFAULT;
    upstream_tl_o.d_opcode   = ds_rsp_q.d_opcode;
    upstream_tl_o.d_param    = ds_rsp_q.d_param;
    upstream_tl_o.d_size     = ds_rsp_q.d_size;
    upstream_tl_o.d_source   = ds_rsp_q.d_source;
    upstream_tl_o.d_sink     = ds_rsp_q.d_sink;
    upstream_tl_o.d_data     = ds_rsp_q.d_data;
    upstream_tl_o.d_user     = ds_rsp_q.d_user;
    upstream_tl_o.d_error    = ds_rsp_q.d_error;
    upstream_tl_o.a_ready    = us2ds_ready;
    upstream_tl_o.d_valid    = ds2us_valid;
    downstream_tl_o.a_valid  = us2ds_fork_valid;
    downstream_tl_o.d_ready  = ds_rsp_wready;
  end


  /////////////////////////
  // Bitmap TL Interface //
  /////////////////////////

  // Assemble read-only request
  always_comb begin : proc_assemble_tl_revbm_req
    // defaults
    revbm_tl_o = tlul_pkg::TL_H2D_DEFAULT;

    revbm_tl_o.a_valid          = revbm_req_valid;
    revbm_tl_o.a_address        = revbm_req_addr;
    revbm_tl_o.a_mask           = '1;
    revbm_tl_o.a_size           = WordSize;
    revbm_tl_o.a_opcode         = tlul_pkg::Get;
    revbm_tl_o.a_user.cmd_intg  = tlul_pkg::get_cmd_intg(revbm_tl_o);
    revbm_tl_o.a_user.data_intg = tlul_pkg::get_data_intg(revbm_tl_o.a_data);
    revbm_tl_o.d_ready          = revbm_rsp_ready;
  end

  // Any error on the bitmap response is treated as revoked, so a corrupted or failed lookup can
  // never let a revoked capability through.
  assign revbm_rsp_err = revbm_tl_i.d_error || revbm_rsp_malformed || revbm_rsp_intg_error;

  // A response that is not a full-word AccessAckData is malformed
  assign revbm_rsp_malformed = (revbm_tl_i.d_opcode != tlul_pkg::AccessAckData) ||
                               (revbm_tl_i.d_size != WordSize);

  // Did we receive a device error or a malformed response?
  assign revbm_device_error_o = revbm_tl_i.d_valid && revbm_tl_o.d_ready &&
                                (revbm_tl_i.d_error || revbm_rsp_malformed);

  // Check the bitmap response integrity; the data integrity is checked by the TRVK core
  tlul_rsp_intg_chk #(
    .EnableRspDataIntgCheck(1'b0)
  ) u_tlul_rsp_intg_chk_revbm (
    .tl_i (revbm_tl_i),
    .err_o(revbm_rsp_intg_error)
  );

  // Mask response integrity error if response is not being handshaked
  assign revbm_rsp_intg_error_o = revbm_rsp_intg_error && revbm_tl_o.d_ready;

  assign unused_revbm_rsp = ^{revbm_tl_i.d_param, revbm_tl_i.d_sink, revbm_tl_i.d_source};

endmodule
