// Two-lane decode between fetch and rename (#193). The single-instruction
// decoders are cut at their outputs. Check storage and order for any decoded
// group, and the operation sent with each instruction, over one transition.
`default_nettype none
module fv_ooo_dec_extra import slop_ooo_pkg::*, slop_bext_pkg::*; (
    input wire clk_i, rst_ni, take_back_i, alone_i,
    input wire [1:0] offer_i, accept_i,
    input wire slop_pkg::fetched_t [1:0] instr_i,
    input wire branch_t [1:0] branch_i,
    input wire fault_i, fault_page_i,
    input wire [63:0] fault_addr_i,
    input wire flush_t flush_i,
    input wire resolve_t resolve_i,
    output wire ok
);
  wire room, empty;
  dec_t [1:0] d;
  slop_pkg::ctrl_t [1:0] ctrl;
  // Fetch and rename transfer prefixes. A fetch fault is always alone.
  wire [1:0] give = room ? {&offer_i && !fault_i, |offer_i} : '0;
  wire [1:0] take = {&accept_i && d[1].valid, (|accept_i) && d[0].valid};
  slop_ooo_decode dut (
      .clk_i, .rst_ni, .room_o(room), .give_i(give), .take_back_i,
      .instr_i, .branch_i, .fault_i, .fault_page_i, .fault_addr_i,
      .flush_i, .resolve_i, .fs_i('0), .vs_i('0), .slower_i('0),
      .dec_o(d), .ctrl_o(ctrl), .take_i(take), .alone_i, .empty_o(empty));

  // Read the four slots in age order. The next row to fill is either
  // free or the older of two groups. Only the older group can have lost
  // its first lane. Check that the saved selectors name the first two.
  wire front = dut.fill_q;
  wire [3:0] used = dut.rows_q.v;
  wire [1:0] pending = take_back_i ? 2'b00 : dut.in_v_q;
  wire space = dut.rows_q.v[front] == 0;
  wire clear = flush_i.valid ? flush_i.steer : resolve_i.valid && resolve_i.redirect;
  logic [1:0] present;
  logic [1:0][1:0] index;
  always_comb begin
    present = '0;
    index = '0;
    for (int i = 0; i < 4; i++) begin
      logic [1:0] slot;
      slot = {front ^ i[1], i[0]};
      if (used[slot] && !present[1]) begin
        index[present[0]] = slot;
        present = {present[0], 1'b1};
      end
    end
  end
  wire shape = dut.in_v_q != 2'b10 &&
               (space || dut.rows_q.v[!front][0]) && dut.rows_q.there == present &&
               (!present[0] || dut.rows_q.at[0] == index[0]) &&
               (!present[1] || dut.rows_q.at[1] == index[1]);

  typedef struct packed {
    dec_t d;
    slop_pkg::ctrl_t c;
    stop_e stop;
    logic alone;
  } item_t;
  wire item_t [3:0] slots = dut.row_q;
  wire item_t first = slots[index[0]], second = slots[index[1]];
  wire single = first.alone || dut.behind_q;
  wire valid0 = present[0] && (!single || alone_i);
  wire valid1 = present[1] && !single && !second.alone;
  wire input_room = space || (dut.in_v_q == 0);
  wire outputs = (room == input_room) && (empty == (used == 0 && pending == 0)) &&
                 (d[0].valid == valid0) && (d[1].valid == valid1);

  // Check the operation by the controls it must deliver to its consumer.
  // The ALU's decode() is also used by the separate ALU equivalence proof.
  function automatic logic operation(input item_t item, input logic [OP_W-1:0] op);
    slop_pkg::ctrl_t c;
    ctrl_t a;
    c = item.c;
    a = decode(op[5:0]);
    case (item.d.unit)
      U_STOP: return op == OP_W'(item.stop);
      U_SLOW: return c.bext ? op[6] && op[5:0] == c.bext_op[5:0] :
                     op[6:4] == 0 && op[3] == c.word_op && op[2:0] == c.funct3;
      U_ALU: ;
      default: return op == OP_W'(c.funct3);
    endcase
    if (op > OP_W'(OP_PACKW)) return 1'b0;
    if (item.d.insn[6:2] inside {5'b00101, 5'b11011}) return a.copy_b;
    if (c.bext) begin
      case (c.bext_op[5:0])
        BOP_ADD_UW, BOP_SH1ADD, BOP_SH2ADD, BOP_SH3ADD, BOP_SH1ADDUW, BOP_SH2ADDUW, BOP_SH3ADDUW:
          return a.add && !a.word && !a.sub && a.uw == (c.bext_op[2] || c.bext_op[5:0] == BOP_ADD_UW) &&
                 a.scale == (c.bext_op[2] ? c.bext_op[1:0] + 2'd1 : c.bext_op[1:0]);
        BOP_ANDN: return a.band && a.invert_b;
        BOP_ORN: return a.bor && a.invert_b;
        BOP_XNOR: return a.bxor && a.invert_b;
        BOP_MIN, BOP_MINU, BOP_MAX, BOP_MAXU:
          return a.minmax && a.max == (c.bext_op[5:0] inside {BOP_MAX, BOP_MAXU}) &&
                 a.unsigned_ == (c.bext_op[5:0] inside {BOP_MINU, BOP_MAXU});
        BOP_SEXT_B: return a.sext_b;
        BOP_SEXT_H: return a.sext_h;
        BOP_ORC_B: return a.orc_b;
        BOP_REV8: return a.rev8;
        BOP_BCLR: return a.bclr;
        BOP_BINV: return a.binv;
        BOP_BSET: return a.bset;
        BOP_CZEQZ: return a.czero && !a.czero_nez;
        BOP_CZNEZ: return a.czero_nez;
        BOP_PACK: return a.pack;
        BOP_PACKH: return a.packh;
        BOP_PACKW: return a.packw;
        default: return a.brev8;
      endcase
    end
    case (c.alu_op)
      slop_pkg::ALU_ADD, slop_pkg::ALU_SUB:
        return a.add && !a.uw && !a.scale && a.sub == (c.alu_op == slop_pkg::ALU_SUB) && a.word == c.word_op;
      slop_pkg::ALU_SLT, slop_pkg::ALU_SLTU:
        return a.less && a.unsigned_ == (c.alu_op == slop_pkg::ALU_SLTU);
      slop_pkg::ALU_AND: return a.band && !a.invert_b;
      slop_pkg::ALU_OR: return a.bor && !a.invert_b;
      slop_pkg::ALU_XOR: return a.bxor && !a.invert_b;
      slop_pkg::ALU_SLL_UW: return a.shift && a.uw;
      slop_pkg::ALU_BEXT: return a.bext;
      slop_pkg::ALU_SLL, slop_pkg::ALU_SRL, slop_pkg::ALU_SRA, slop_pkg::ALU_ROL, slop_pkg::ALU_ROR:
        return a.shift && !a.uw && !a.bext && a.word == c.word_op &&
               a.left == (c.alu_op inside {slop_pkg::ALU_SLL, slop_pkg::ALU_ROL}) &&
               a.rotate == (c.alu_op inside {slop_pkg::ALU_ROL, slop_pkg::ALU_ROR}) &&
               a.arith == (c.alu_op == slop_pkg::ALU_SRA);
      default: return a.copy_b;
    endcase
  endfunction

  logic [1:0] delivered;
  for (genvar l = 0; l < 2; l++) begin : g_rename
    wire item_t item = slots[index[l]];
    dec_t expected;
    always_comb begin
      expected = item.d;
      expected.valid = 1'b1;
      expected.op = d[l].op;
    end
    assign delivered[l] = !d[l].valid ||
        (d[l] == expected && ctrl[l] == item.c && operation(item, d[l].op));
  end

  // One-step induction. Reset establishes the shape. Remove a prefix,
  // append the group in the input register if there is room, and retain
  // any unconsumed entries without changing their data.
  logic [3:0] remain;
  always_comb begin
    remain = used;
    if (take[0]) remain[index[0]] = 1'b0;
    if (take[1]) remain[index[1]] = 1'b0;
    if (space) remain[2*front+:2] = pending;
  end
  logic check_q, front_q, behind_q;
  logic [1:0] pending_q;
  logic [3:0] used_q;
  item_t [3:0] saved;
  always_ff @(posedge clk_i) begin
    check_q   <= !rst_ni || shape;
    front_q   <= rst_ni && (space && pending != 0 ? !front : front);
    behind_q  <= rst_ni && (take[0] ? first.alone : dut.behind_q);
    pending_q <= (!rst_ni || clear) ? '0 : input_room ? give : pending;
    used_q    <= (!rst_ni || clear) ? '0 : remain;
    for (int i = 0; i < 4; i++)
      saved[i] <= (space && i[1] == front) ? dut.fresh[i[0]] : slots[i];
  end
  logic [3:0] kept;
  for (genvar i = 0; i < 4; i++)
    assign kept[i] = !used[i] || slots[i] == saved[i];
  logic [1:0] captured;
  for (genvar l = 0; l < 2; l++) begin : g_lane
    slop_pkg::fetched_t incoming, held;
    branch_t branch;
    logic fault, page;
    always_comb begin
      incoming = instr_i[l];
      if (l == 0 && fault_i) incoming.ptgt = fault_addr_i;
    end
    always_ff @(posedge clk_i) begin
      held <= input_room ? incoming : dut.in_q[l].i;
      branch <= input_room ? branch_i[l] : dut.in_q[l].branch;
      fault <= input_room ? (l == 0 && fault_i) : dut.in_q[l].fault;
      page <= input_room ? fault_page_i : dut.in_q[l].page;
    end
    assign captured[l] = !dut.in_v_q[l] || dut.in_q[l] == {held, branch, fault, page};
  end
  wire state_ok = used == used_q && front == front_q && dut.behind_q == behind_q &&
                  dut.in_v_q == pending_q && (&kept) && (&captured);
  wire reset_ok = used == 0 && dut.in_v_q == 0 && !front && !dut.behind_q && shape;
  assign ok = !rst_ni ? reset_ok : (!check_q || (shape && state_ok)) &&
                                   (!shape || (outputs && (&delivered)));
endmodule
`default_nettype wire
