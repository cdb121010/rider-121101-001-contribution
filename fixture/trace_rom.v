module trace_rom #(
    parameter FILE = "samples/normal.hex"
)(input wire [4:0] address, output wire [63:0] word);
    reg [63:0] memory [0:31];
    initial $readmemh(FILE, memory);
    assign word = memory[address];
endmodule
