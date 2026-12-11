/*
 * Copyright (c) 2026 Protocol Emulator ASIC Project
 * SPDX-License-Identifier: Apache-2.0
 */

`default_nettype none

module tt_um_protocol_emu (
    input  wire [7:0] ui_in,    // Host loader / control interface
    output wire [7:0] uo_out,   // Protocol output pins (mirror of pins_out)
    input  wire [7:0] uio_in,   // Protocol input pins
    output wire [7:0] uio_out,  // Protocol bidirectional output pins
    output wire [7:0] uio_oe,   // Protocol pin direction (1 = output, 0 = input/Hi-Z)
    input  wire       ena,      // Always 1 when design is powered
    input  wire       clk,      // Project clock (e.g., 50 MHz)
    input  wire       rst_n     // Active-low synchronous reset
);

    // -------------------------------------------------------------------------
    // Host Interface Mapping on ui_in:
    //   ui_in[7]   : run_en  (1 = run state machine, 0 = pause for loading)
    //   ui_in[6]   : wr_stb  (rising-edge write strobe)
    //   ui_in[5:4] : cmd     (00 = load 16-bit instr [4 nibbles],
    //                         01 = push 8-bit TX byte [2 nibbles],
    //                         10 = set 8-bit clock divider [2 nibbles],
    //                         11 = reset PC & loader address)
    //   ui_in[3:0] : nibble  (4-bit data payload)
    // -------------------------------------------------------------------------
    wire       run_en = ui_in[7];
    wire       wr_stb = ui_in[6];
    wire [1:0] cmd    = ui_in[5:4];
    wire [3:0] nibble = ui_in[3:0];

    reg wr_stb_d;
    wire wr_pulse = wr_stb & ~wr_stb_d;

    // -------------------------------------------------------------------------
    // Instruction Memory (32 x 16-bit) & Loader State
    // -------------------------------------------------------------------------
    reg [15:0] imem [0:31];
    reg [4:0]  load_addr;
    reg [1:0]  nibble_cnt;
    reg [15:0] shift_load;

    // -------------------------------------------------------------------------
    // Clock Divider (generates 1-cycle sm_tick)
    // -------------------------------------------------------------------------
    reg [7:0] clk_div_max;
    reg [7:0] clk_div_cnt;
    wire      sm_tick = run_en && (clk_div_cnt == clk_div_max);

    // -------------------------------------------------------------------------
    // TX & RX FIFOs (4-entry x 8-bit each)
    // -------------------------------------------------------------------------
    reg [7:0] tx_fifo [0:3];
    reg [1:0] tx_wr_ptr, tx_rd_ptr;
    reg [2:0] tx_count;
    wire      tx_empty = (tx_count == 3'd0);
    wire      tx_full  = (tx_count == 3'd4);

    reg [7:0] rx_fifo [0:3];
    reg [1:0] rx_wr_ptr, rx_rd_ptr;
    reg [2:0] rx_count;
    wire      rx_full  = (rx_count == 3'd4);

    // -------------------------------------------------------------------------
    // State Machine Core Registers
    // -------------------------------------------------------------------------
    reg [4:0]  pc;
    reg [4:0]  delay_cnt;
    reg [7:0]  pins_out;
    reg [7:0]  pindirs;
    reg [31:0] x_reg;
    reg [31:0] y_reg;
    reg [31:0] osr;
    reg [31:0] isr;
    reg [5:0]  osr_cnt; // Bits shifted out so far (8 = empty)
    reg [5:0]  isr_cnt; // Bits shifted in so far

    // Instruction Decode
    wire [15:0] instr   = imem[pc];
    wire [2:0]  op      = instr[15:13];
    wire [4:0]  delay   = instr[12:8];
    wire [2:0]  f_dst   = instr[7:5];
    wire [4:0]  f_val   = instr[4:0];
    wire        f_nobk  = instr[7];
    wire        f_pol   = instr[7];
    wire [2:0]  f_pin   = instr[2:0];
    wire [2:0]  f_cond  = instr[7:5];
    wire [4:0]  f_addr  = instr[4:0];
    wire        f_inv   = instr[3];
    wire [2:0]  f_src   = instr[2:0];

    // Helper for MOV source mux
    reg [31:0] mov_src_val;
    always @(*) begin
        case (f_src)
            3'd0:    mov_src_val = {24'b0, uio_in};
            3'd1:    mov_src_val = x_reg;
            3'd2:    mov_src_val = y_reg;
            3'd3:    mov_src_val = isr;
            3'd4:    mov_src_val = osr;
            default: mov_src_val = 32'b0;
        endcase
        if (f_inv)
            mov_src_val = ~mov_src_val;
    end

    integer i;
    reg stall;
    reg jump_taken;
    reg tx_pop, rx_push;
    reg [7:0] tx_push_byte;
    reg       tx_push_en;

    always @(posedge clk) begin
        if (!rst_n) begin
            wr_stb_d    <= 1'b0;
            load_addr   <= 5'd0;
            nibble_cnt  <= 2'd0;
            shift_load  <= 16'd0;
            clk_div_max <= 8'd0;
            clk_div_cnt <= 8'd0;

            tx_wr_ptr   <= 2'd0;
            tx_rd_ptr   <= 2'd0;
            tx_count    <= 3'd0;
            rx_wr_ptr   <= 2'd0;
            rx_rd_ptr   <= 2'd0;
            rx_count    <= 3'd0;

            pc          <= 5'd0;
            delay_cnt   <= 5'd0;
            pins_out    <= 8'd0;
            pindirs     <= 8'd0;
            x_reg       <= 32'd0;
            y_reg       <= 32'd0;
            osr         <= 32'd0;
            isr         <= 32'd0;
            osr_cnt     <= 6'd8; // Start empty
            isr_cnt     <= 6'd0;

            for (i = 0; i < 32; i = i + 1) imem[i] <= 16'd0;
            for (i = 0; i < 4; i = i + 1) begin
                tx_fifo[i] <= 8'd0;
                rx_fifo[i] <= 8'd0;
            end
        end else begin
            wr_stb_d <= wr_stb;

            // Default FIFO strobes
            tx_push_en   = 1'b0;
            tx_push_byte = 8'd0;
            tx_pop       = 1'b0;
            rx_push      = 1'b0;

            // -----------------------------------------------------------------
            // 1. Host Loader & Command Handling
            // -----------------------------------------------------------------
            if (wr_pulse) begin
                case (cmd)
                    2'b00: begin // Load 16-bit instruction (MSB nibble first)
                        shift_load <= {shift_load[11:0], nibble};
                        if (nibble_cnt == 2'd3) begin
                            imem[load_addr] <= {shift_load[11:0], nibble};
                            load_addr       <= load_addr + 5'd1;
                            nibble_cnt      <= 2'd0;
                        end else begin
                            nibble_cnt <= nibble_cnt + 2'd1;
                        end
                    end
                    2'b01: begin // Push 8-bit byte to TX FIFO (high nibble first)
                        shift_load[7:0] <= {shift_load[3:0], nibble};
                        if (nibble_cnt[0] == 1'b1) begin
                            tx_push_en   = !tx_full;
                            tx_push_byte = {shift_load[3:0], nibble};
                            nibble_cnt   <= 2'd0;
                        end else begin
                            nibble_cnt <= 2'd1;
                        end
                    end
                    2'b10: begin // Set 8-bit clock divider (high nibble first)
                        shift_load[7:0] <= {shift_load[3:0], nibble};
                        if (nibble_cnt[0] == 1'b1) begin
                            clk_div_max <= {shift_load[3:0], nibble};
                            nibble_cnt  <= 2'd0;
                        end else begin
                            nibble_cnt <= 2'd1;
                        end
                    end
                    2'b11: begin // Soft reset PC & loader pointer
                        load_addr  <= 5'd0;
                        nibble_cnt <= 2'd0;
                        pc         <= 5'd0;
                        delay_cnt  <= 5'd0;
                    end
                endcase
            end

            // -----------------------------------------------------------------
            // 2. Clock Divider
            // -----------------------------------------------------------------
            if (!run_en) begin
                clk_div_cnt <= 8'd0;
            end else if (clk_div_cnt == clk_div_max) begin
                clk_div_cnt <= 8'd0;
            end else begin
                clk_div_cnt <= clk_div_cnt + 8'd1;
            end

            // -----------------------------------------------------------------
            // 3. State Machine Execution
            // -----------------------------------------------------------------
            if (sm_tick) begin
                if (delay_cnt != 5'd0) begin
                    delay_cnt <= delay_cnt - 5'd1;
                end else begin
                    stall      = 1'b0;
                    jump_taken = 1'b0;

                    case (op)
                        // 000: SET dst, val
                        3'b000: begin
                            case (f_dst)
                                3'd0: pins_out <= {3'b0, f_val};
                                3'd1: pindirs  <= {3'b0, f_val};
                                3'd2: x_reg    <= {27'b0, f_val};
                                3'd3: y_reg    <= {27'b0, f_val};
                                default: ;
                            endcase
                        end

                        // 001: OUT dst, n (shift n LSB bits from OSR)
                        3'b001: begin
                            case (f_dst)
                                3'd0: pins_out <= (pins_out & ~((8'h01 << f_val) - 8'h01)) |
                                                  (osr[7:0] &  ((8'h01 << f_val) - 8'h01));
                                3'd1: pindirs  <= (pindirs  & ~((8'h01 << f_val) - 8'h01)) |
                                                  (osr[7:0] &  ((8'h01 << f_val) - 8'h01));
                                3'd2: x_reg    <= osr & ((32'h1 << f_val) - 32'h1);
                                3'd3: y_reg    <= osr & ((32'h1 << f_val) - 32'h1);
                                default: ;
                            endcase
                            osr     <= osr >> f_val;
                            osr_cnt <= osr_cnt + {1'b0, f_val};
                        end

                        // 010: IN src, n (shift n bits into ISR)
                        3'b010: begin
                            case (f_src)
                                3'd0: isr <= (isr << f_val) | ({24'b0, uio_in} & ((32'h1 << f_val) - 32'h1));
                                3'd1: isr <= (isr << f_val) | (x_reg & ((32'h1 << f_val) - 32'h1));
                                3'd2: isr <= (isr << f_val) | (y_reg & ((32'h1 << f_val) - 32'h1));
                                3'd3: isr <= (isr << f_val); // NULL (zeros)
                                default: ;
                            endcase
                            isr_cnt <= isr_cnt + {1'b0, f_val};
                        end

                        // 011: PULL [noblock]
                        3'b011: begin
                            if (!tx_empty) begin
                                osr     <= {24'b0, tx_fifo[tx_rd_ptr]};
                                osr_cnt <= 6'd0;
                                tx_pop  = 1'b1;
                            end else if (f_nobk) begin
                                osr     <= x_reg;
                                osr_cnt <= 6'd0;
                            end else begin
                                stall = 1'b1;
                            end
                        end

                        // 100: PUSH [noblock]
                        3'b100: begin
                            if (!rx_full) begin
                                rx_push = 1'b1;
                                isr     <= 32'd0;
                                isr_cnt <= 6'd0;
                            end else if (f_nobk) begin
                                isr     <= 32'd0;
                                isr_cnt <= 6'd0;
                            end else begin
                                stall = 1'b1;
                            end
                        end

                        // 101: WAIT pol, pin
                        3'b101: begin
                            if (uio_in[f_pin] != f_pol)
                                stall = 1'b1;
                        end

                        // 110: JMP cond, addr
                        3'b110: begin
                            case (f_cond)
                                3'd0: jump_taken = 1'b1;
                                3'd1: begin
                                    jump_taken = (x_reg != 32'd0);
                                    x_reg      <= x_reg - 32'd1;
                                end
                                3'd2: begin
                                    jump_taken = (y_reg != 32'd0);
                                    y_reg      <= y_reg - 32'd1;
                                end
                                3'd3: jump_taken = uio_in[0];
                                3'd4: jump_taken = (osr_cnt < 6'd8);
                                default: jump_taken = 1'b0;
                            endcase
                        end

                        // 111: MOV dst, src
                        3'b111: begin
                            case (f_dst)
                                3'd0: pins_out <= mov_src_val[7:0];
                                3'd1: pindirs  <= mov_src_val[7:0];
                                3'd2: x_reg    <= mov_src_val;
                                3'd3: begin isr <= mov_src_val; isr_cnt <= 6'd0; end
                                3'd4: begin osr <= mov_src_val; osr_cnt <= 6'd0; end
                                default: ;
                            endcase
                        end
                    endcase

                    if (!stall) begin
                        pc        <= jump_taken ? f_addr : (pc + 5'd1);
                        delay_cnt <= delay;
                    end
                end
            end

            // -----------------------------------------------------------------
            // 4. TX & RX FIFO Updates
            // -----------------------------------------------------------------
            if (tx_push_en && !tx_pop) begin
                tx_fifo[tx_wr_ptr] <= tx_push_byte;
                tx_wr_ptr          <= tx_wr_ptr + 2'd1;
                tx_count           <= tx_count + 3'd1;
            end else if (!tx_push_en && tx_pop) begin
                tx_rd_ptr          <= tx_rd_ptr + 2'd1;
                tx_count           <= tx_count - 3'd1;
            end else if (tx_push_en && tx_pop) begin
                tx_fifo[tx_wr_ptr] <= tx_push_byte;
                tx_wr_ptr          <= tx_wr_ptr + 2'd1;
                tx_rd_ptr          <= tx_rd_ptr + 2'd1;
            end

            if (rx_push) begin
                rx_fifo[rx_wr_ptr] <= isr[7:0];
                rx_wr_ptr          <= rx_wr_ptr + 2'd1;
                rx_count           <= rx_count + 3'd1;
            end
        end
    end

    assign uo_out  = pins_out;
    assign uio_out = pins_out;
    assign uio_oe  = pindirs;

    wire _unused = &{ena, 1'b0};

endmodule

`default_nettype wire
