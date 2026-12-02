library IEEE;
use IEEE.STD_LOGIC_1164.all;
use IEEE.NUMERIC_STD.all;
use STD.TEXTIO.all;
use STD.ENV.all;

-- runs the validation tests, then replays trace_file if one is given
-- trace lines: "I 00000000" fetch, "R 00002010" load, "W 00002010" store
entity tb_cache is
    generic (
        trace_file : string := "";
        l1_fa      : integer := 0;
        l1_block   : positive := 16;
        l2_block   : positive := 32
    );
end entity;

architecture sim of tb_cache is
    signal clk   : STD_LOGIC := '0';
    signal rst   : STD_LOGIC := '1';
    signal start : STD_LOGIC := '0';
    signal kind  : STD_LOGIC_VECTOR(1 downto 0) := "00";
    signal addr  : STD_LOGIC_VECTOR(31 downto 0) := (others => '0');
    signal done  : STD_LOGIC;
    signal accesses, l1i_miss, l1d_miss, l1_miss, l2_miss, wb_l1, wb_l2, wb_total : natural;

    function fa_bool return boolean is
    begin
        return l1_fa /= 0;
    end function;

    function hex_val(c : character) return integer is
    begin
        case c is
            when '0' to '9' => return character'pos(c) - character'pos('0');
            when 'a' to 'f' => return character'pos(c) - character'pos('a') + 10;
            when 'A' to 'F' => return character'pos(c) - character'pos('A') + 10;
            when others => return -1;
        end case;
    end function;
begin
    clk <= not clk after 5 ns;

    dut : entity work.mem_hierarchy
        generic map (l1i_block => l1_block, l1d_block => l1_block, l1_fa => fa_bool, l2_block => l2_block)
        port map (clk => clk, rst => rst, start => start, kind => kind, addr => addr, done => done,
                  accesses => accesses, l1i_miss => l1i_miss, l1d_miss => l1d_miss, l1_miss => l1_miss,
                  l2_miss => l2_miss, wb_l1 => wb_l1, wb_l2 => wb_l2, wb_total => wb_total);

    process
        constant k_if : STD_LOGIC_VECTOR(1 downto 0) := "00";
        constant k_rd : STD_LOGIC_VECTOR(1 downto 0) := "01";
        constant k_wr : STD_LOGIC_VECTOR(1 downto 0) := "10";
        variable n_lines : natural;
        file tf : text;
        variable fstat : file_open_status;
        variable l : line;
        variable k : STD_LOGIC_VECTOR(1 downto 0);
        variable a : UNSIGNED(31 downto 0);
        variable v, p : integer;
        variable ok : boolean;
        variable cost2 : integer;

        procedure do_access(kk : in STD_LOGIC_VECTOR(1 downto 0); aa : in UNSIGNED(31 downto 0)) is
        begin
            kind <= kk;
            addr <= STD_LOGIC_VECTOR(aa);
            start <= '1';
            wait until rising_edge(clk);
            start <= '0';
            wait until rising_edge(clk) and done = '1';
        end procedure;

        procedure acc(kk : in STD_LOGIC_VECTOR(1 downto 0); aa : in natural) is
        begin
            do_access(kk, to_unsigned(aa, 32));
        end procedure;

        procedure fresh is
        begin
            rst <= '1';
            wait until rising_edge(clk);
            wait until rising_edge(clk);
            rst <= '0';
            wait until rising_edge(clk);
        end procedure;

        -- negative expected value = dont check that counter
        procedure expect(name : in string; e_l1, e_l2, e_wb : in integer) is
        begin
            assert e_l1 < 0 or l1_miss = e_l1
                report name & ": l1 misses expected " & integer'image(e_l1) & " got " & integer'image(l1_miss)
                severity failure;
            assert e_l2 < 0 or l2_miss = e_l2
                report name & ": l2 misses expected " & integer'image(e_l2) & " got " & integer'image(l2_miss)
                severity failure;
            assert e_wb < 0 or wb_total = e_wb
                report name & ": write backs expected " & integer'image(e_wb) & " got " & integer'image(wb_total)
                severity failure;
            report "PASS " & name & " (l1_miss=" & integer'image(l1_miss) & " l2_miss=" &
                   integer'image(l2_miss) & " wb=" & integer'image(wb_total) & ")" severity note;
        end procedure;

        -- expected value for direct mapped vs fully associative
        function sel(dm, fa : integer) return integer is
        begin
            if l1_fa /= 0 then return fa; else return dm; end if;
        end function;

        function max1(x : integer) return integer is
        begin
            if x < 1 then return 1; else return x; end if;
        end function;
    begin
        report "validation: l1_fa=" & integer'image(l1_fa) & " l1 block=" & integer'image(l1_block) &
               " l2 block=" & integer'image(l2_block) severity note;
        fresh;

        for i in 0 to 3 loop acc(k_rd, i * 4); end loop;
        expect("S1 sequential words", max1(16 / l1_block), 1, 0);

        -- 0 and 0x400 share an index in a 1kb direct mapped cache
        fresh;
        acc(k_rd, 16#0000#); acc(k_rd, 16#0400#); acc(k_rd, 16#0000#);
        expect("S2 conflict misses", sel(3, 2), 2, 0);

        fresh;
        acc(k_wr, 16#0000#); acc(k_rd, 16#0400#);
        expect("S3 write then evict", 2, 2, sel(1, 0));

        -- 0x4000 maps onto the same l2 line as 0
        fresh;
        acc(k_wr, 16#0000#); acc(k_rd, 16#0400#); acc(k_rd, 16#4000#);
        expect("S4 dirty l2 eviction", 3, 3, sel(2, 0));

        fresh;
        acc(k_if, 16#0100#); acc(k_rd, 16#0100#);
        expect("S5 split l1, unified l2", 2, 1, 0);

        fresh;
        acc(k_if, 16#0000#); acc(k_if, 16#0400#); acc(k_if, 16#0000#);
        expect("S6 icache never writes back", sel(3, 2), 2, 0);

        -- touch 0..n-1, 0, n, 0, 1 gives n+2 misses
        fresh;
        n_lines := 1024 / l1_block;
        for i in 0 to n_lines - 1 loop acc(k_rd, i * l1_block); end loop;
        acc(k_rd, 0); acc(k_rd, n_lines * l1_block); acc(k_rd, 0); acc(k_rd, l1_block);
        expect("S7 replacement", n_lines + 2, -1, -1);

        report "ALL VALIDATION TESTS PASSED" severity note;

        if trace_file'length > 0 then
            fresh;
            file_open(fstat, tf, trace_file, read_mode);
            assert fstat = open_ok report "cant open " & trace_file severity failure;
            while not endfile(tf) loop
                readline(tf, l);
                ok := false;
                if l'length >= 3 then
                    case l(l'low) is
                        when 'I' => k := "00"; ok := true;
                        when 'R' => k := "01"; ok := true;
                        when 'W' => k := "10"; ok := true;
                        when others => ok := false;
                    end case;
                end if;
                if ok then
                    a := (others => '0');
                    p := l'low + 2;
                    while p <= l'high loop
                        v := hex_val(l(p));
                        exit when v < 0;
                        a := shift_left(a, 4) or to_unsigned(v, 32);
                        p := p + 1;
                    end loop;
                    do_access(k, a);
                end if;
                deallocate(l);
            end loop;
            file_close(tf);

            -- cost*2 so it stays an integer
            cost2 := l1_miss + 2 * (l2_miss + wb_total);
            report "RESULT accesses=" & integer'image(accesses) & " l1_miss=" & integer'image(l1_miss) &
                   " l2_miss=" & integer'image(l2_miss) & " wb=" & integer'image(wb_total) &
                   " cost=" & integer'image(cost2 / 2) & "." & integer'image((cost2 mod 2) * 5) severity note;
        end if;
        finish;
    end process;
end architecture;
