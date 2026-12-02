import csv
import itertools
import subprocess
import sys
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

M32 = 0xFFFFFFFF

def sext(v, bits):
    return v - (1 << bits) if v & (1 << (bits - 1)) else v

def run_binary(path, mem_bytes=1 << 20, max_steps=5_000_000):
    code = Path(path).read_bytes()
    mem = bytearray(mem_bytes)
    mem[:len(code)] = code
    x = [0] * 32
    pc, steps, trace = 0, 0, []

    def load(ad, size, signed):
        trace.append(("R", ad))
        v = int.from_bytes(mem[ad:ad + size], "little")
        return sext(v, size * 8) & M32 if signed else v

    def store(ad, size, val):
        trace.append(("W", ad))
        mem[ad:ad + size] = (val & ((1 << (size * 8)) - 1)).to_bytes(size, "little")

    while steps < max_steps:
        inst = int.from_bytes(mem[pc:pc + 4], "little")
        trace.append(("I", pc))
        op, rd, f3 = inst & 0x7F, (inst >> 7) & 31, (inst >> 12) & 7
        rs1, rs2, f7 = (inst >> 15) & 31, (inst >> 20) & 31, inst >> 25
        a, b = x[rs1], x[rs2]
        sa, sb = sext(a, 32), sext(b, 32)
        imm_i = sext(inst >> 20, 12)
        imm_s = sext(((inst >> 25) << 5) | ((inst >> 7) & 31), 12)
        imm_b = sext((((inst >> 31) & 1) << 12) | (((inst >> 7) & 1) << 11) |
                     (((inst >> 25) & 63) << 5) | (((inst >> 8) & 15) << 1), 13)
        imm_j = sext((((inst >> 31) & 1) << 20) | (((inst >> 12) & 255) << 12) |
                     (((inst >> 20) & 1) << 11) | (((inst >> 21) & 1023) << 1), 21)
        nxt, val = (pc + 4) & M32, None

        if op == 0x37:
            val = inst & 0xFFFFF000
        elif op == 0x17:
            val = (pc + (inst & 0xFFFFF000)) & M32
        elif op == 0x6F:
            val, nxt = nxt, (pc + imm_j) & M32
        elif op == 0x67:
            val, nxt = nxt, ((a + imm_i) & M32) & ~1
        elif op == 0x63:
            taken = {0: a == b, 1: a != b, 4: sa < sb, 5: sa >= sb, 6: a < b, 7: a >= b}[f3]
            if taken:
                nxt = (pc + imm_b) & M32
        elif op == 0x03:
            size, signed = {0: (1, True), 1: (2, True), 2: (4, False), 4: (1, False), 5: (2, False)}[f3]
            val = load((a + imm_i) & M32, size, signed)
        elif op == 0x23:
            store((a + imm_s) & M32, {0: 1, 1: 2, 2: 4}[f3], b)
        elif op == 0x13:
            sh = rs2
            val = {0: (a + imm_i) & M32, 2: int(sa < imm_i), 3: int(a < (imm_i & M32)),
                   4: (a ^ imm_i) & M32, 6: (a | imm_i) & M32, 7: (a & imm_i) & M32,
                   1: (a << sh) & M32, 5: ((sa >> sh) & M32) if f7 == 0x20 else a >> sh}[f3]
        elif op == 0x33:
            sh = b & 31
            val = {0: ((a - b) if f7 == 0x20 else (a + b)) & M32, 1: (a << sh) & M32,
                   2: int(sa < sb), 3: int(a < b), 4: a ^ b,
                   5: ((sa >> sh) & M32) if f7 == 0x20 else a >> sh, 6: a | b, 7: a & b}[f3]
        elif op == 0x73:
            return trace
        elif op != 0x0F:
            raise RuntimeError(f"{path}: unsupported instruction {inst:08X} at pc {pc:X}")

        if val is not None and rd:
            x[rd] = val & M32
        pc, steps = nxt, steps + 1
    raise RuntimeError(f"{path}: didnt halt")


class Cache:
    def __init__(self, size, block, fully_assoc):
        self.n = size // block
        self.shift = block.bit_length() - 1
        self.fa = fully_assoc
        if fully_assoc:
            self.lines = OrderedDict()
        else:
            self.ibits = self.n.bit_length() - 1
            self.tags = [None] * self.n
            self.dirty = [False] * self.n

    # returns (hit, address of the dirty block that got evicted or None)
    def access(self, addr, write):
        blk = addr >> self.shift
        if self.fa:
            lines = self.lines
            if blk in lines:
                lines.move_to_end(blk)
                if write:
                    lines[blk] = True
                return True, None
            ev = None
            if len(lines) >= self.n:
                vb, vd = lines.popitem(last=False)
                if vd:
                    ev = vb << self.shift
            lines[blk] = write
            return False, ev
        idx = blk & (self.n - 1)
        tag = blk >> self.ibits
        if self.tags[idx] == tag:
            if write:
                self.dirty[idx] = True
            return True, None
        ev = None
        if self.tags[idx] is not None and self.dirty[idx]:
            ev = ((self.tags[idx] << self.ibits) | idx) << self.shift
        self.tags[idx] = tag
        self.dirty[idx] = write
        return False, ev


def simulate(trace, fa, l1_block, l2_block):
    l1i = Cache(1024, l1_block, fa)
    l1d = Cache(1024, l1_block, fa)
    l2 = Cache(16384, l2_block, False)
    c = {"l1_miss": 0, "l2_miss": 0, "wb_l1": 0, "wb_l2": 0}

    def l2_access(addr, write):
        hit, ev = l2.access(addr, write)
        if not hit:
            c["l2_miss"] += 1
            if ev is not None:
                c["wb_l2"] += 1

    for kind, addr in trace:
        l1 = l1i if kind == "I" else l1d
        hit, ev = l1.access(addr, kind == "W")
        if hit:
            continue
        c["l1_miss"] += 1
        if ev is not None:
            c["wb_l1"] += 1
            l2_access(ev, True)
        l2_access(addr, False)

    c["wb"] = c["wb_l1"] + c["wb_l2"]
    c["cost"] = 0.5 * c["l1_miss"] + c["l2_miss"] + c["wb"]
    return c

def configs():
    for fa, l1b, l2b in itertools.product((False, True), (4, 8, 16, 32), (16, 32, 64)):
        if l1b <= l2b:
            yield fa, l1b, l2b

def vhdl_check(benches):
    here = Path(__file__).resolve().parent
    a = subprocess.run(["ghdl", "-a", "--std=08", "cache.vhd", "tb_cache.vhd"],
                       cwd=here, capture_output=True, text=True)
    if a.returncode:
        sys.exit("vhdl analysis failed:\n" + a.stdout + a.stderr)

    def one(job):
        name, fa, l1b, l2b = job
        cmd = ["ghdl", "-r", "--std=08", "tb_cache", f"-gtrace_file={name}.trace",
               f"-gl1_fa={int(fa)}", f"-gl1_block={l1b}", f"-gl2_block={l2b}"]
        p = subprocess.run(cmd, cwd=here, capture_output=True, text=True)
        out = p.stdout + p.stderr
        line = next((l for l in out.splitlines() if "RESULT" in l), None)
        if p.returncode or "ALL VALIDATION TESTS PASSED" not in out or not line:
            sys.exit("vhdl run failed: " + " ".join(cmd) + "\n" + out)
        return dict(kv.split("=") for kv in line.split("RESULT")[1].split())

    jobs = [(n, *cfg) for n in benches for cfg in configs()]
    print(f"\nrunning {len(jobs)} vhdl simulations...")
    with ThreadPoolExecutor() as ex:
        got = list(ex.map(one, jobs))

    bad = 0
    for (n, fa, l1b, l2b), g in zip(jobs, got):
        want = benches[n][(fa, l1b, l2b)]
        if (int(g["l1_miss"]), int(g["l2_miss"]), int(g["wb"]), float(g["cost"])) != \
                (want["l1_miss"], want["l2_miss"], want["wb"], want["cost"]):
            bad += 1
            print("mismatch", n, fa, l1b, l2b, g, want)
    if bad:
        print(f"{bad} mismatches")
    else:
        print(f"validation tests passed in every run, vhdl matches python on all {len(jobs)} runs")


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if not args:
        sys.exit("usage: python sweep.py bench*.bin [--vhdl]")
    here = Path(__file__).resolve().parent

    benches = {}
    for path in args:
        name = Path(path).stem
        trace = run_binary(path)
        (here / f"{name}.trace").write_text("".join(f"{k} {a:08X}\n" for k, a in trace))
        benches[name] = {cfg: simulate(trace, *cfg) for cfg in configs()}
        n = {k: sum(1 for t, _ in trace if t == k) for k in "IRW"}
        print(f"{name}: {len(trace)} accesses (fetch {n['I']}, load {n['R']}, store {n['W']})")

    with open(here / "results.csv", "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["benchmark", "l1_type", "l1_block", "l2_block", "l1_misses", "l2_misses",
                    "wb_l1_to_l2", "wb_l2_to_mem", "wb_total", "cost"])
        for n, res in benches.items():
            for (fa, l1b, l2b), c in res.items():
                w.writerow([n, "FA" if fa else "DM", l1b, l2b, c["l1_miss"], c["l2_miss"],
                            c["wb_l1"], c["wb_l2"], c["wb"], f"{c['cost']:.1f}"])

    name_of = lambda cfg: f"L1 {'FA' if cfg[0] else 'DM'}, L1 block {cfg[1]}B, L2 block {cfg[2]}B"
    print("\nbest config per benchmark:")
    for n, res in benches.items():
        cfg = min(res, key=lambda k: res[k]["cost"])
        print(f"  {n:8s} cost {res[cfg]['cost']:9.1f}   {name_of(cfg)}")

    total = {cfg: sum(res[cfg]["cost"] for res in benches.values()) for cfg in configs()}
    print("\nbest overall (lowest total cost):")
    for cfg in sorted(total, key=total.get)[:5]:
        print(f"  total {total[cfg]:10.1f}   {name_of(cfg)}")

    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
    except ImportError:
        print("\nwrote results.csv and the traces (no matplotlib, skipped the plot)")
        plt = None

    if plt:
        cols = min(4, len(benches))
        rows = -(-len(benches) // cols)
        fig, axes = plt.subplots(rows, cols, figsize=(4.2 * cols, 3.4 * rows), squeeze=False)
        colour = {16: "#1f77b4", 32: "#2ca02c", 64: "#d62728"}
        for ax, (n, res) in zip(axes.flat, benches.items()):
            for fa, style in ((False, "-"), (True, "--")):
                for l2b in (16, 32, 64):
                    pts = [(l1b, res[(fa, l1b, l2b)]["cost"]) for l1b in (4, 8, 16, 32) if (fa, l1b, l2b) in res]
                    ax.plot(*zip(*pts), style, marker="o", ms=3, color=colour[l2b],
                            label=f"{'FA' if fa else 'DM'}, L2 {l2b}B")
            ax.set_title(n)
            ax.set_xscale("log", base=2)
            ax.set_xticks([4, 8, 16, 32])
            ax.set_xticklabels([4, 8, 16, 32])
            ax.set_xlabel("L1 block (B)")
            ax.set_ylabel("cost")
            ax.grid(alpha=.3)
        axes.flat[0].legend(fontsize=6)
        for ax in list(axes.flat)[len(benches):]:
            ax.axis("off")
        fig.suptitle("cost = 0.5 x L1 misses + L2 misses + write backs (lower is better)")
        fig.tight_layout()
        fig.savefig(here / "cost_plot.png", dpi=150)
        print("\nwrote results.csv, cost_plot.png and a .trace per benchmark")

    if "--vhdl" in sys.argv:
        vhdl_check(benches)


if __name__ == "__main__":
    main()
