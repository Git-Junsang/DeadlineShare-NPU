// mul.v - 부호 있는 INT8 곱셈기
module mul #(
    parameter DATA_W = 8,
    parameter OUT_W  = 2 * DATA_W
) (
    input  signed [DATA_W-1:0] i_weight,
    input  signed [DATA_W-1:0] i_activation,
    output signed [OUT_W-1:0]  o_product
);

    assign o_product = i_weight * i_activation;

endmodule
