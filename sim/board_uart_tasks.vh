// UART stimulus for board tests with the 10-control-clock baud divider.
    task uart_byte;
        input [7:0] value; integer i;
        begin
            uart=0; repeat(10) @(negedge clk);
            for(i=0;i<8;i=i+1) begin uart=value[i]; repeat(10) @(negedge clk); end
            uart=1; repeat(12) @(negedge clk);
        end
    endtask
    task command;
        input [7:0] addr; input [31:0] value; input corrupt;
        begin
            uart_byte(8'haa); uart_byte(8'h55); uart_byte(addr); uart_byte(value[31:24]);
            uart_byte(value[23:16]); uart_byte(value[15:8]); uart_byte(value[7:0]);
            uart_byte(8'hff^addr^value[31:24]^value[23:16]^value[15:8]^value[7:0]^corrupt);
        end
    endtask
