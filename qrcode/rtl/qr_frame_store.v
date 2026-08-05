// qr_frame_store.v -- double-buffered 1-bit binary frame store for QR detect.
//
// 480x272 x 1 bit = 130,560 bits = 16 M9K per bank, 32 M9K total.
// One bit per M9K word (8192x1) so ANY pixel is readable in a single cycle:
// vertical verification and rectification sampling address pixels directly
// without byte/bit unpacking. Write bank alternates each frame (ping-pong):
// while frame N streams in on bank A, the completed frame N-1 stays readable
// on bank B for the verify/rectify stages.
//
// Inference notes: plain synchronous-read RAM; do NOT use combinational
// reads here (that was the LAB-blowup trap in sobel_edge.v / bnn v1).

module qr_frame_store #(
    parameter H_PIX = 480,
    parameter V_PIX = 272,
    parameter AW    = 17          // ceil(log2(H_PIX*V_PIX))
)(
    input              clk,
    input              rst_n,

    // streaming write port (pixel stream)
    input              we,
    input  [AW-1:0]    waddr,
    input              wdata,

    // random read port (1-cycle latency)
    input  [AW-1:0]    raddr,
    output reg         rdata,

    // frame ping-pong
    input              swap,       // pulse at frame end
    output reg         bank        // 0 = writing mem0/reading mem1
);

    localparam DEPTH = H_PIX * V_PIX;

    reg mem0 [0:DEPTH-1];
    reg mem1 [0:DEPTH-1];

    reg rdata0, rdata1;

    always @(posedge clk) begin
        if (!bank) begin
            if (we)
                mem0[waddr] <= wdata;
            rdata1 <= mem1[raddr];
        end
        else begin
            if (we)
                mem1[waddr] <= wdata;
            rdata0 <= mem0[raddr];
        end
    end

    assign rdata = bank ? rdata0 : rdata1;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            bank <= 1'b0;
        else if (swap)
            bank <= ~bank;
    end

endmodule
