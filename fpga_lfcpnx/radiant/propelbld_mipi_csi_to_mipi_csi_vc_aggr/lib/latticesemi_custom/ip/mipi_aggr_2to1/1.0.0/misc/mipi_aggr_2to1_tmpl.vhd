component mipi_aggr_2to1 is
    port(
        arst_n: in std_logic;
        s_byte_clk0: in std_logic;
        s_tvalid0: in std_logic;
        s_tdata0: in std_logic_vector(31 downto 0);
        s_tlast0: in std_logic;
        s_tuser0: in std_logic_vector(77 downto 0);
        s_tready0: out std_logic;
        s_overflow0: out std_logic;
        s_byte_clk1: in std_logic;
        s_tvalid1: in std_logic;
        s_tdata1: in std_logic_vector(31 downto 0);
        s_tlast1: in std_logic;
        s_tuser1: in std_logic_vector(77 downto 0);
        s_tready1: out std_logic;
        s_overflow1: out std_logic;
        m_byte_clk: in std_logic;
        m_tvalid: out std_logic;
        m_tdata: out std_logic_vector(31 downto 0);
        m_tuser: out std_logic_vector(77 downto 0);
        m_tlast: out std_logic;
        m_tready: in std_logic
    );
end component;

__: mipi_aggr_2to1 port map(
    arst_n=>,
    s_byte_clk0=>,
    s_tvalid0=>,
    s_tdata0=>,
    s_tlast0=>,
    s_tuser0=>,
    s_tready0=>,
    s_overflow0=>,
    s_byte_clk1=>,
    s_tvalid1=>,
    s_tdata1=>,
    s_tlast1=>,
    s_tuser1=>,
    s_tready1=>,
    s_overflow1=>,
    m_byte_clk=>,
    m_tvalid=>,
    m_tdata=>,
    m_tuser=>,
    m_tlast=>,
    m_tready=>
);
