`timescale 1ns / 1ps
module medicine_alert_nexys4ddr #(
    parameter integer CLK_HZ = 100_000_000,
    parameter integer DEMO_MINUTE_TICKS = 100_000_000, // 1 second per simulated minute
    parameter [32:0] REAL_MINUTE_TICKS = 33'd6_000_000_000, // 60 seconds * 100 MHz
    parameter integer ALERT_TIMEOUT_SECONDS = 10
)(
    input  wire        CLK100MHZ,
    input  wire        BTNC,
    input  wire        BTNU,
    input  wire        BTND,
    input  wire        BTNL,
    input  wire        BTNR,
    input  wire [15:0] SW,
    output reg  [15:0] LED,
    output reg  [6:0]  SEG,  // CA..CG, active low
    output reg         DP,   // active low
    output reg  [7:0]  AN,   // active low
    output wire        JA1   // optional external buzzer driver control
);

    // Synchronize button inputs to the FPGA clock. Edge pulses are used so a
    // held button does not repeatedly increment a value.
    reg [4:0] btn_sync1 = 0, btn_sync2 = 0, btn_prev = 0;
    wire [4:0] btn_now = {BTNR, BTNL, BTND, BTNU, BTNC};
    always @(posedge CLK100MHZ) begin
        btn_sync1 <= btn_now;
        btn_sync2 <= btn_sync1;
        btn_prev  <= btn_sync2;
    end
    wire press_c = btn_sync2[0] & ~btn_prev[0];
    wire press_u = btn_sync2[1] & ~btn_prev[1];
    wire press_d = btn_sync2[2] & ~btn_prev[2];
    wire press_l = btn_sync2[3] & ~btn_prev[3];
    wire press_r = btn_sync2[4] & ~btn_prev[4];

    localparam [2:0] IDLE=3'd0, SET_MEDICINE=3'd1, MONITOR=3'd2,
                     ALERT=3'd3, ACKNOWLEDGED=3'd4, MISSED=3'd5;
    reg [2:0] state = IDLE;

    reg [4:0] hour_now = 0;      // 0..23
    reg [5:0] minute_now = 0;    // 0..59
    reg [4:0] sched_hour [0:2];
    reg [5:0] sched_min  [0:2];
    reg [2:0] slot = 0;
    reg edit_minute = 0;         // 0=edit hour, 1=edit minute
    reg [1:0] due_slot = 0;
    reg [32:0] time_divider = 0;
    reg [31:0] timeout_counter = 0;
    reg [2:0] taken_flags = 0;
    reg [2:0] missed_flags = 0;
    reg [2:0] fired_today = 0;
    reg [31:0] scan_divider = 0;
    reg [3:0] scan_digit = 0;
    reg [3:0] digit_value;
    reg [7:0] display_digits [0:7];
    integer i;

    wire [32:0] minute_limit = SW[0] ? DEMO_MINUTE_TICKS : REAL_MINUTE_TICKS;
    wire [31:0] timeout_limit = CLK_HZ * ALERT_TIMEOUT_SECONDS;

    // Initialize three example schedules: 00:01, 00:02, 00:03.
    initial begin
        sched_hour[0]=0; sched_min[0]=1;
        sched_hour[1]=0; sched_min[1]=2;
        sched_hour[2]=0; sched_min[2]=3;
        for (i=0;i<3;i=i+1) begin
            display_digits[i]=0;
        end
    end

    // Main clock/time counter and FSM. Time comparison occurs once per minute
    // tick, and fired_today prevents a schedule from re-triggering that day.
    always @(posedge CLK100MHZ) begin
        if (time_divider >= minute_limit-1) begin
            time_divider <= 0;
            if (minute_now == 59) begin
                minute_now <= 0;
                if (hour_now == 23) begin
                    hour_now <= 0;
                    fired_today <= 0;
                    taken_flags <= 0;
                    missed_flags <= 0;
                end else hour_now <= hour_now + 1'b1;
            end else minute_now <= minute_now + 1'b1;
        end else time_divider <= time_divider + 1'b1;

        case (state)
            IDLE: begin
                timeout_counter <= 0;
                if (press_c) begin
                    state <= SET_MEDICINE;
                    slot <= 0;
                    edit_minute <= 0;
                end else state <= MONITOR;
            end

            SET_MEDICINE: begin
                if (press_l) edit_minute <= ~edit_minute;
                if (press_u) begin
                    if (!edit_minute) begin
                        if (sched_hour[slot] == 23) sched_hour[slot] <= 0;
                        else sched_hour[slot] <= sched_hour[slot] + 1'b1;
                    end else begin
                        if (sched_min[slot] == 59) sched_min[slot] <= 0;
                        else sched_min[slot] <= sched_min[slot] + 1'b1;
                    end
                end
                if (press_d) begin
                    if (!edit_minute) begin
                        if (sched_hour[slot] == 0) sched_hour[slot] <= 23;
                        else sched_hour[slot] <= sched_hour[slot] - 1'b1;
                    end else begin
                        if (sched_min[slot] == 0) sched_min[slot] <= 59;
                        else sched_min[slot] <= sched_min[slot] - 1'b1;
                    end
                end
                if (press_r) begin
                    if (slot == 2) begin slot <= 0; state <= MONITOR; end
                    else slot <= slot + 1'b1;
                    edit_minute <= 0;
                end
            end

            MONITOR: begin
                timeout_counter <= 0;
                if (press_c) begin
                    state <= SET_MEDICINE;
                    slot <= 0;
                    edit_minute <= 0;
                end else if ((hour_now == sched_hour[0]) && (minute_now == sched_min[0]) && !fired_today[0]) begin
                    due_slot <= 0; fired_today[0] <= 1'b1; state <= ALERT;
                end else if ((hour_now == sched_hour[1]) && (minute_now == sched_min[1]) && !fired_today[1]) begin
                    due_slot <= 1; fired_today[1] <= 1'b1; state <= ALERT;
                end else if ((hour_now == sched_hour[2]) && (minute_now == sched_min[2]) && !fired_today[2]) begin
                    due_slot <= 2; fired_today[2] <= 1'b1; state <= ALERT;
                end
            end

            ALERT: begin
                if (press_l) begin
                    taken_flags[due_slot] <= 1'b1;
                    state <= ACKNOWLEDGED;
                    timeout_counter <= 0;
                end else if (timeout_counter >= timeout_limit-1) begin
                    missed_flags[due_slot] <= 1'b1;
                    state <= MISSED;
                    timeout_counter <= 0;
                end else timeout_counter <= timeout_counter + 1'b1;
            end

            ACKNOWLEDGED: begin timeout_counter <= 0; state <= MONITOR; end
            MISSED:       begin timeout_counter <= 0; state <= MONITOR; end
            default: state <= IDLE;
        endcase
    end

    // Display layout: HH-MM on the right four digits during monitoring.
    // During alert, show slot number and status: 1=medicine 1, etc.
    // Seven-segment outputs are active-low on Nexys4 DDR.
    function [6:0] seg7;
        input [3:0] x;
        begin
            case (x)
                0: seg7=7'b1000000; 1: seg7=7'b1111001;
                2: seg7=7'b0100100; 3: seg7=7'b0110000;
                4: seg7=7'b0011001; 5: seg7=7'b0010010;
                6: seg7=7'b0000010; 7: seg7=7'b1111000;
                8: seg7=7'b0000000; 9: seg7=7'b0010000;
                10: seg7=7'b0001000; 11: seg7=7'b0000011; // A,b
                12: seg7=7'b1000110; 13: seg7=7'b0100001; // C,d
                14: seg7=7'b0000110; 15: seg7=7'b0001110; // E,F
            endcase
        end
    endfunction

    always @* begin
        LED = 16'b0;
        LED[0] = (state == ALERT);
        LED[1] = (state == ALERT && due_slot == 0);
        LED[2] = (state == ALERT && due_slot == 1);
        LED[3] = (state == ALERT && due_slot == 2);
        LED[4] = (state == ACKNOWLEDGED);
        LED[5] = (state == MISSED);
        LED[6] = taken_flags[0]; LED[7] = taken_flags[1]; LED[8] = taken_flags[2];
        LED[9] = missed_flags[0]; LED[10] = missed_flags[1]; LED[11] = missed_flags[2];
    end

    // Optional buzzer logic output. Connect JA1 only through a suitable
    // transistor/driver stage to an external buzzer; do not drive a buzzer directly.
    assign JA1 = (state == ALERT) ? scan_divider[15] : 1'b0;

    always @(posedge CLK100MHZ) begin
        scan_divider <= scan_divider + 1'b1;
        if (scan_divider[16:0] == 0) scan_digit <= scan_digit + 1'b1;
    end

    always @* begin
        // default blank all digits; active-low AN means 1=off
        AN = 8'b11111111;
        SEG = 7'b1111111;
        DP = 1'b1;
        digit_value = 0;
        if (state == SET_MEDICINE) begin
            case (scan_digit[2:0])
                0: begin AN=8'b11111110; digit_value=sched_min[slot]%10; end
                1: begin AN=8'b11111101; digit_value=sched_min[slot]/10; end
                2: begin AN=8'b11111011; digit_value=sched_hour[slot]%10; end
                3: begin AN=8'b11110111; digit_value=sched_hour[slot]/10; end
                4: begin AN=8'b11101111; digit_value=slot+1; end
                default: begin AN=8'b11111111; digit_value=0; end
            endcase
            SEG=seg7(digit_value);
            DP=~edit_minute;
        end else if (state == ALERT) begin
            AN=8'b11111110;
            digit_value=due_slot+1;
            SEG=seg7(digit_value);
            DP=1'b0;
        end else if (state == MISSED) begin
            AN=8'b11111110; SEG=seg7(4'd13); // d for missed
        end else if (state == ACKNOWLEDGED) begin
            AN=8'b11111110; SEG=seg7(4'd10); // A for acknowledged
        end else begin
            case (scan_digit[2:0])
                0: begin AN=8'b11111110; digit_value=minute_now%10; end
                1: begin AN=8'b11111101; digit_value=minute_now/10; end
                2: begin AN=8'b11111011; digit_value=hour_now%10; end
                3: begin AN=8'b11110111; digit_value=hour_now/10; end
                default: begin AN=8'b11111111; digit_value=0; end
            endcase
            SEG=seg7(digit_value);
            if (scan_digit[2:0] == 2) DP=1'b0; // colon-like separator via DP
        end
    end
endmodule
