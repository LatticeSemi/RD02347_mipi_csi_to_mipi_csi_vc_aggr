component i2c_mux_1to2 is
    port(
        clk_i: in std_logic;
        rst_n_i: in std_logic;
        tgt_irq_i: in std_logic;
        ctrl_irq0_i: in std_logic;
        ctrl_irq1_i: in std_logic;
        tgt_psel_o: out std_logic;
        tgt_paddr_o: out std_logic_vector(5 downto 0);
        tgt_pwdata_o: out std_logic_vector(31 downto 0);
        tgt_pwrite_o: out std_logic;
        tgt_penable_o: out std_logic;
        tgt_pslverr_i: in std_logic;
        tgt_pready_i: in std_logic;
        tgt_prdata_i: in std_logic_vector(31 downto 0);
        ctrl_psel0_o: out std_logic;
        ctrl_paddr0_o: out std_logic_vector(5 downto 0);
        ctrl_pwdata0_o: out std_logic_vector(31 downto 0);
        ctrl_pwrite0_o: out std_logic;
        ctrl_penable0_o: out std_logic;
        ctrl_pslverr0_i: in std_logic;
        ctrl_pready0_i: in std_logic;
        ctrl_prdata0_i: in std_logic_vector(31 downto 0);
        ctrl_psel1_o: out std_logic;
        ctrl_paddr1_o: out std_logic_vector(5 downto 0);
        ctrl_pwdata1_o: out std_logic_vector(31 downto 0);
        ctrl_pwrite1_o: out std_logic;
        ctrl_penable1_o: out std_logic;
        ctrl_pslverr1_i: in std_logic;
        ctrl_pready1_i: in std_logic;
        ctrl_prdata1_i: in std_logic_vector(31 downto 0)
    );
end component;

__: i2c_mux_1to2 port map(
    clk_i=>,
    rst_n_i=>,
    tgt_irq_i=>,
    ctrl_irq0_i=>,
    ctrl_irq1_i=>,
    tgt_psel_o=>,
    tgt_paddr_o=>,
    tgt_pwdata_o=>,
    tgt_pwrite_o=>,
    tgt_penable_o=>,
    tgt_pslverr_i=>,
    tgt_pready_i=>,
    tgt_prdata_i=>,
    ctrl_psel0_o=>,
    ctrl_paddr0_o=>,
    ctrl_pwdata0_o=>,
    ctrl_pwrite0_o=>,
    ctrl_penable0_o=>,
    ctrl_pslverr0_i=>,
    ctrl_pready0_i=>,
    ctrl_prdata0_i=>,
    ctrl_psel1_o=>,
    ctrl_paddr1_o=>,
    ctrl_pwdata1_o=>,
    ctrl_pwrite1_o=>,
    ctrl_penable1_o=>,
    ctrl_pslverr1_i=>,
    ctrl_pready1_i=>,
    ctrl_prdata1_i=>
);
