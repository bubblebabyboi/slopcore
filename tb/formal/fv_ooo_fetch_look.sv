// Verify the prediction check on one fetch step (#193). Scan instructions
// in program order, including one that starts in the preceding step.
// Registers give the search for planted bugs a state.
`default_nettype none
module fv_ooo_fetch_look import slop_ooo_fetch_pkg::*; (
    input wire              clk_i,
    input wire [3:0][15:0]  parcel_i,
    input wire [1:0]        start_i,
    input wire              word_i,
    input wire              half_i,
    input wire [15:0]       low_i,
    input wire meets_t      said_i
);
  logic [3:0][15:0] parcel, prior;
  logic [1:0] start;
  logic word, half, right;
  logic [15:0] low;
  meets_t said, got;
  logic [3:0] ends_at, wide, opens;
  always_ff @(posedge clk_i)
    {parcel, start, word, half, low, said} <= {parcel_i, start_i, word_i, half_i, low_i, said_i};

  // Fetch saves the first half and its predecode together.
  slop_ooo_fetch_look dut (
      .parcel_i(parcel), .start_i(start), .word_i(word), .half_i(half), .low_i(low),
      .first_i(first_half(low)), .said_i(said), .right_o(right), .meets_o(got),
      .ends_o(ends_at), .wide_o(wide), .prior_o(prior), .opens_o(opens));

  // Classify complete instructions. In particular, a JALR return depends
  // on all five bits of rs1, which straddle the two parcels.
  function automatic kind_e classify(input logic is_wide, input logic [31:0] insn);
    logic link, base;
    link = insn[11:7] inside {5'd1, 5'd5};
    base = insn[19:15] inside {5'd1, 5'd5};
    if (is_wide) begin
      case (insn[6:0])
        7'h63: if (insn[14:12] inside {0, 1, 4, 5, 6, 7}) return BRANCH;
        7'h6f: return link ? CALL : JUMP;
        7'h67: if (insn[14:12] == 0) return link ? INDIRECT_CALL : base ? RETURN : INDIRECT;
        default: ;
      endcase
    end else begin
      case ({insn[15:13], insn[1:0]})
        5'b10101: return JUMP;
        5'b11001, 5'b11101: return BRANCH;
        5'b10010: if (insn[6:2] == 0 && insn[11:7] != 0)
                    return insn[12] ? INDIRECT_CALL : link ? RETURN : INDIRECT;
        default: ;
      endcase
    end
    return NOTHING;
  endfunction

  meets_t want;
  logic [3:0] complete, opening, second;
  logic [3:0][15:0] first;
  logic pending, agrees;
  logic [15:0] previous;
  kind_e kind;
  always_comb begin
    want = '0;
    complete = '0;
    opening = '0;
    second = '0;
    first = '0;
    pending = half;
    previous = low;
    kind = NOTHING;
    for (int i = 0; i < 4; i++) begin
      if (i >= start && i <= (word ? {start[1], 1'b1} : 2'd3)) begin
        if (!pending && parcel[i][1:0] == 2'b11) begin
          opening[i] = 1'b1;
          previous = parcel[i];
          pending = 1'b1;
        end else begin
          complete[i] = 1'b1;
          second[i] = pending;
          first[i] = previous;
          kind = classify(pending, pending ? {parcel[i], previous} : {16'b0, parcel[i]});
          if (kind != NOTHING) begin
            if (want.kind == NOTHING)
              want = '{kind: kind, last: 2'(i), wide: pending, more: 1'b0};
            else if (want.kind == BRANCH) want.more = 1'b1;
          end
          pending = 1'b0;
        end
      end
    end
    agrees = (said.kind == want.kind) && ((want.kind == NOTHING) ||
             ((said.last == want.last) && (said.wide == want.wide) &&
              ((want.kind != BRANCH) || (said.more == want.more))));
  end
  always_comb begin
    a_bounds: assert (ends_at == complete && opens == opening);
    a_width:  assert ((wide & complete) == second);
    a_first:  assert (got == want);
    a_guess:  assert (right == agrees);
    c_empty:  cover (word && start == 1 && opening[1] && complete == 0);
    c_split:  cover (half && start == 2 && got.last == 2 && got.kind == RETURN && right);
    c_short:  cover (got.kind == JUMP && !got.wide && right);
    c_call:   cover (got.kind == CALL && got.wide && right);
    c_more:   cover (want.more && right);
    c_missed: cover (want.more && !said.more && said.kind == BRANCH &&
                     said.last == want.last && said.wide == want.wide && !right);
    c_late:   cover (want.more && said.kind == BRANCH && said.last > want.last && !right);
    c_false:  cover (want.kind == NOTHING && said.kind != NOTHING && !right);
  end
  for (genvar i = 0; i < 4; i++) begin : g_prior
    always_comb if (second[i]) begin
      a_prior: assert (prior[i] == first[i]);
    end
  end
endmodule
`default_nettype wire
