library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

entity tb_benchmark is
    generic (PROGRAM_FILE : string := "programs/bench1.bin";
             MAX_CYCLES : positive := 10000000;
             TRACE_FILE : string := "";
             VERBOSE : boolean := true);
end entity;
architecture sim of tb_benchmark is
    signal clk : std_logic := '0';
    signal reset : std_logic := '1';
    signal pc, inst, result, reg_data, mem_data : std_logic_vector(31 downto 0);
    signal halted : std_logic;
begin
    clk <= not clk after 5 ns;
    dut: entity work.cpu
        generic map(PROGRAM_FILE => PROGRAM_FILE, MEM_BYTES => 65536, TRACE_FILE => TRACE_FILE, VERBOSE => VERBOSE)
        port map(clk => clk, reset => reset, pc_out => pc, instruction_out => inst,
                 result_out => result, halted => halted, debug_reg_select => "10001",
                 debug_reg_data => reg_data, debug_mem_addr => x"00000000", debug_mem_data => mem_data);
    process
        variable cycles : natural := 0;
    begin
        wait until falling_edge(clk);
        reset <= '0';
        while halted /= '1' and cycles < MAX_CYCLES loop
            wait until falling_edge(clk);
            cycles := cycles + 1;
        end loop;
        assert halted = '1' report "FAIL: timeout " & PROGRAM_FILE severity failure;
        assert inst = x"00000073" and reg_data = x"0000000A" and pc = x"00000010"
            report "FAIL: unexpected halt " & PROGRAM_FILE severity failure;
        report "PASS: " & PROGRAM_FILE & " reached exit ECALL; cycles=" & integer'image(cycles) severity note;
        finish;
        wait;
    end process;
end architecture;
