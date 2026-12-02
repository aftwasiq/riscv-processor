library IEEE;
use IEEE.STD_LOGIC_1164.all;
use IEEE.NUMERIC_STD.all;
-- write back cache, direct mapped or fully associative (lru)
entity wb_cache is
    generic (
        cache_bytes : positive := 1024;
        block_bytes : positive := 16;
        fully_assoc : boolean := false;
        read_only   : boolean := false
    );
    port (
        clk, rst    : in STD_LOGIC;
        req, wr     : in STD_LOGIC;
        addr        : in STD_LOGIC_VECTOR(31 downto 0);
        resp        : out STD_LOGIC;
        hit         : out STD_LOGIC;
        evict_dirty : out STD_LOGIC;
        evict_addr  : out STD_LOGIC_VECTOR(31 downto 0)
    );
end entity;

architecture RTL of wb_cache is
    function log2(n : positive) return natural is
        variable r : natural := 0;
        variable v : positive := n;
    begin
        while v > 1 loop
            v := v / 2;
            r := r + 1;
        end loop;
        return r;
    end function;

    function pick(c : boolean; a, b : positive) return positive is
    begin
        if c then return a; else return b; end if;
    end function;

    constant num_lines   : positive := cache_bytes / block_bytes;
    constant ways        : positive := pick(fully_assoc, num_lines, 1);
    constant sets        : positive := num_lines / ways;
    constant offset_bits : natural := log2(block_bytes);
    constant index_bits  : natural := log2(sets);

    type tag_array is array (0 to num_lines - 1) of UNSIGNED(31 downto 0);
    type stamp_array is array (0 to num_lines - 1) of natural;
begin
    process(clk)
        variable valid  : STD_LOGIC_VECTOR(0 to num_lines - 1) := (others => '0');
        variable dirty  : STD_LOGIC_VECTOR(0 to num_lines - 1) := (others => '0');
        variable tags   : tag_array := (others => (others => '0'));
        variable stamp  : stamp_array := (others => 0);
        variable tick   : natural := 0;
        variable blk, tag, vblk : UNSIGNED(31 downto 0);
        variable set_i, base, victim : natural;
        variable found  : boolean;
        variable oldest : natural;
    begin
        if rising_edge(clk) then
            resp <= '0';
            if rst = '1' then
                valid := (others => '0');
                dirty := (others => '0');
                tick := 0;
                hit <= '0';
                evict_dirty <= '0';
                evict_addr <= (others => '0');
            elsif req = '1' then
                tick := tick + 1;
                blk := shift_right(UNSIGNED(addr), offset_bits);
                set_i := to_integer(blk and to_unsigned(sets - 1, 32));
                tag := shift_right(blk, index_bits);
                base := set_i * ways;

                found := false;
                victim := base;
                for w in 0 to ways - 1 loop
                    if valid(base + w) = '1' and tags(base + w) = tag then
                        found := true;
                        victim := base + w;
                        exit;
                    end if;
                end loop;

                if found then
                    stamp(victim) := tick;
                    if wr = '1' and not read_only then
                        dirty(victim) := '1';
                    end if;
                    hit <= '1';
                    evict_dirty <= '0';
                    evict_addr <= (others => '0');
                else
                    -- first empty way, otherwise the least recently used
                    oldest := natural'high;
                    victim := base;
                    for w in 0 to ways - 1 loop
                        if valid(base + w) = '0' then
                            victim := base + w;
                            exit;
                        elsif stamp(base + w) < oldest then
                            oldest := stamp(base + w);
                            victim := base + w;
                        end if;
                    end loop;

                    if valid(victim) = '1' and dirty(victim) = '1' then
                        vblk := shift_left(tags(victim), index_bits) or to_unsigned(set_i, 32);
                        evict_dirty <= '1';
                        evict_addr <= STD_LOGIC_VECTOR(shift_left(vblk, offset_bits));
                    else
                        evict_dirty <= '0';
                        evict_addr <= (others => '0');
                    end if;

                    valid(victim) := '1';
                    tags(victim) := tag;
                    stamp(victim) := tick;
                    if wr = '1' and not read_only then
                        dirty(victim) := '1';
                    else
                        dirty(victim) := '0';
                    end if;
                    hit <= '0';
                end if;
                resp <= '1';
            end if;
        end if;
    end process;
end architecture;


library IEEE;
use IEEE.STD_LOGIC_1164.all;
use IEEE.NUMERIC_STD.all;

-- l1 instruction + l1 data (1kb each) and a unified 16kb l2
-- kind: "00" fetch, "01" read, "10" write
entity mem_hierarchy is
    generic (
        l1i_block : positive := 16;
        l1d_block : positive := 16;
        l1_fa     : boolean := false;
        l2_block  : positive := 32
    );
    port (
        clk, rst : in STD_LOGIC;
        start    : in STD_LOGIC;
        kind     : in STD_LOGIC_VECTOR(1 downto 0);
        addr     : in STD_LOGIC_VECTOR(31 downto 0);
        done     : out STD_LOGIC;
        accesses : out natural;
        l1i_miss : out natural;
        l1d_miss : out natural;
        l1_miss  : out natural;
        l2_miss  : out natural;
        wb_l1    : out natural;
        wb_l2    : out natural;
        wb_total : out natural
    );
end entity;

architecture RTL of mem_hierarchy is
    type state_t is (s_idle, s_l1_issue, s_l1_wait, s_wb_clr, s_wb_wait,
                     s_fill_clr, s_fill_wait, s_done);
    signal state  : state_t := s_idle;
    signal kind_r : STD_LOGIC_VECTOR(1 downto 0) := "00";
    signal addr_r : STD_LOGIC_VECTOR(31 downto 0) := (others => '0');

    signal l1_wr   : STD_LOGIC := '0';
    signal l1_addr : STD_LOGIC_VECTOR(31 downto 0) := (others => '0');
    signal l1i_req, l1d_req : STD_LOGIC := '0';
    signal l1i_resp, l1i_hit, l1i_evd : STD_LOGIC;
    signal l1d_resp, l1d_hit, l1d_evd : STD_LOGIC;
    signal l1i_eva, l1d_eva : STD_LOGIC_VECTOR(31 downto 0);

    signal l2_req, l2_wr : STD_LOGIC := '0';
    signal l2_addr : STD_LOGIC_VECTOR(31 downto 0) := (others => '0');
    signal l2_resp, l2_hit, l2_evd : STD_LOGIC;
    signal l2_eva : STD_LOGIC_VECTOR(31 downto 0);

    signal c_acc, c_l1i, c_l1d, c_l2, c_wb1, c_wb2 : natural := 0;
begin
    assert l1i_block <= l2_block and l1d_block <= l2_block
        report "l1 block cant be bigger than l2 block" severity failure;

    u_l1i : entity work.wb_cache
        generic map (cache_bytes => 1024, block_bytes => l1i_block, fully_assoc => l1_fa, read_only => true)
        port map (clk => clk, rst => rst, req => l1i_req, wr => l1_wr, addr => l1_addr,
                  resp => l1i_resp, hit => l1i_hit, evict_dirty => l1i_evd, evict_addr => l1i_eva);

    u_l1d : entity work.wb_cache
        generic map (cache_bytes => 1024, block_bytes => l1d_block, fully_assoc => l1_fa, read_only => false)
        port map (clk => clk, rst => rst, req => l1d_req, wr => l1_wr, addr => l1_addr,
                  resp => l1d_resp, hit => l1d_hit, evict_dirty => l1d_evd, evict_addr => l1d_eva);

    u_l2 : entity work.wb_cache
        generic map (cache_bytes => 16384, block_bytes => l2_block, fully_assoc => false, read_only => false)
        port map (clk => clk, rst => rst, req => l2_req, wr => l2_wr, addr => l2_addr,
                  resp => l2_resp, hit => l2_hit, evict_dirty => l2_evd, evict_addr => l2_eva);

    accesses <= c_acc;
    l1i_miss <= c_l1i;
    l1d_miss <= c_l1d;
    l1_miss  <= c_l1i + c_l1d;
    l2_miss  <= c_l2;
    wb_l1    <= c_wb1;
    wb_l2    <= c_wb2;
    wb_total <= c_wb1 + c_wb2;

    process(clk)
        variable sel_hit : STD_LOGIC;
        variable sel_evd : STD_LOGIC;
        variable sel_eva : STD_LOGIC_VECTOR(31 downto 0);
    begin
        if rising_edge(clk) then
            done <= '0';
            if rst = '1' then
                state <= s_idle;
                l1i_req <= '0';
                l1d_req <= '0';
                l2_req <= '0';
                c_acc <= 0; c_l1i <= 0; c_l1d <= 0; c_l2 <= 0; c_wb1 <= 0; c_wb2 <= 0;
            else
                case state is
                    when s_idle =>
                        if start = '1' then
                            kind_r <= kind;
                            addr_r <= addr;
                            l1_addr <= addr;
                            if kind = "10" then l1_wr <= '1'; else l1_wr <= '0'; end if;
                            if kind = "00" then l1i_req <= '1'; else l1d_req <= '1'; end if;
                            c_acc <= c_acc + 1;
                            state <= s_l1_issue;
                        end if;

                    when s_l1_issue =>
                        l1i_req <= '0';
                        l1d_req <= '0';
                        state <= s_l1_wait;

                    when s_l1_wait =>
                        if kind_r = "00" then
                            sel_hit := l1i_hit; sel_evd := l1i_evd; sel_eva := l1i_eva;
                        else
                            sel_hit := l1d_hit; sel_evd := l1d_evd; sel_eva := l1d_eva;
                        end if;
                        if sel_hit = '1' then
                            state <= s_done;
                        else
                            if kind_r = "00" then c_l1i <= c_l1i + 1; else c_l1d <= c_l1d + 1; end if;
                            if sel_evd = '1' then
                                -- dirty victim goes to l2 first
                                c_wb1 <= c_wb1 + 1;
                                l2_wr <= '1';
                                l2_addr <= sel_eva;
                                l2_req <= '1';
                                state <= s_wb_clr;
                            else
                                l2_wr <= '0';
                                l2_addr <= addr_r;
                                l2_req <= '1';
                                state <= s_fill_clr;
                            end if;
                        end if;

                    when s_wb_clr =>
                        l2_req <= '0';
                        state <= s_wb_wait;

                    when s_wb_wait =>
                        if l2_hit = '0' then
                            c_l2 <= c_l2 + 1;
                            if l2_evd = '1' then c_wb2 <= c_wb2 + 1; end if;
                        end if;
                        l2_wr <= '0';
                        l2_addr <= addr_r;
                        l2_req <= '1';
                        state <= s_fill_clr;

                    when s_fill_clr =>
                        l2_req <= '0';
                        state <= s_fill_wait;

                    when s_fill_wait =>
                        if l2_hit = '0' then
                            c_l2 <= c_l2 + 1;
                            if l2_evd = '1' then c_wb2 <= c_wb2 + 1; end if;
                        end if;
                        state <= s_done;

                    when s_done =>
                        done <= '1';
                        state <= s_idle;
                end case;
            end if;
        end if;
    end process;
end architecture;
