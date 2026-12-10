`timescale 1ns/1ps
module trace_tb;
    parameter FILE="samples/normal.hex";
    reg clk=0, reset=0;
    reg [4:0] address=0;
    wire [63:0] word;
    integer index=0, limit=0;
    always #5 clk=~clk;
    trace_rom #(.FILE(FILE)) source(address,word);
    initial begin
        $dumpfile("build/input.vcd");
        $dumpvars(0,trace_tb);
        if (^word === 1'bx) $finish_and_return(2);
        for(index=0;index<32;index=index+1) begin
            address=index;
            #1;
            if(word[39:32] != 0) begin
                repeat(word[63:56]) @(posedge clk);
                reset=(word[47:40]==7);
                $display("INPUT index=%0d time=%0t reset=%b type=%0d A=%0d B=%0d",
                         index,$time,reset,word[47:40],word[39:24],word[23:8]);
                reset=0;
                limit=limit+1;
            end
        end
        if(limit<2) $finish_and_return(3);
        $display("input_records=%0d",limit);
        $finish;
    end
endmodule
