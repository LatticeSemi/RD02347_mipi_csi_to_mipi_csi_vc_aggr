component mipi_csi_tx0 is
    port(
        clk_p_io: inout std_logic;
        clk_n_io: inout std_logic;
        d_p_io: inout std_logic_vector(3 downto 0);
        d_n_io: inout std_logic_vector(3 downto 0);
        ref_clk_i: in std_logic;
        ref_rst_n_i: in std_logic;
        byte_clk_o: out std_logic;
        eclk_syncclk_o: out std_logic;
        eclk_ready_o: out std_logic;
        eclk_reset_o: out std_logic;
        tinit_done_o: out std_logic;
        pll_clkop_i: in std_logic;
        pll_clkos_i: in std_logic;
        axis_byte_tready_o: out std_logic;
        axis_byte_tvalid_i: in std_logic;
        axis_byte_tdata_i: in std_logic_vector(31 downto 0);
        axis_byte_tuser_i: in std_logic_vector(77 downto 0);
        axis_byte_tlast_i: in std_logic;
        axis_vid_clk_i: in std_logic;
        axis_vid_rst_n_i: in std_logic
    );
end component;

__: mipi_csi_tx0 port map(
    clk_p_io=>,
    clk_n_io=>,
    d_p_io=>,
    d_n_io=>,
    ref_clk_i=>,
    ref_rst_n_i=>,
    byte_clk_o=>,
    eclk_syncclk_o=>,
    eclk_ready_o=>,
    eclk_reset_o=>,
    tinit_done_o=>,
    pll_clkop_i=>,
    pll_clkos_i=>,
    axis_byte_tready_o=>,
    axis_byte_tvalid_i=>,
    axis_byte_tdata_i=>,
    axis_byte_tuser_i=>,
    axis_byte_tlast_i=>,
    axis_vid_clk_i=>,
    axis_vid_rst_n_i=>
);
